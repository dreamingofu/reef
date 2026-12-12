"""Signed-session host (sources/signed_session.py), offline: a scripted fake HTTP client stands in for the gateway.

Protocol vectors are fixed values, not recomputed by the code under test: the signatures were produced with the
OpenSSL CLI (`openssl dgst -sha256 -hmac KEY -binary | base64url`, no padding) by following protocol.rs
signed_headers() of github.com/mornyeapp/Mornye at commit 1d7f60f5 line by line; QB_VECTOR is the root
supervisor's independent fixture (/tmp/reef-session-root-openssl-vector.json). File names are `shasum -a 256` of
the scope lines, epochs come from `date -u`. Nothing here talks to a network.
"""
import json
import logging
import os
import stat
import threading
import time
from types import SimpleNamespace

import pytest
import requests
from requests.structures import CaseInsensitiveDict

from sources import signed_session as ss
from sources.signed_session import (SCOPES, Cancelled, ConnectionRequired, DeadlineExceeded, GatewayError,
                                    NetworkError, PendingStateError, ProtocolError, ProviderUnavailable,
                                    RequestRefused, SignedSessionHost, StoreError, Superseded, VerificationRequired)

T0 = 1792672496789_000_000  # 2026-10-22T12:34:56.789Z
S = 1_000_000_000
INSTALL = "00112233445566778899aabbccddeeff"
STATE = "5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea"
NONCE = "0123456789abcdef01234567"
SECRET = "fixture-secret"
SID = "fixture-session"
LATER = "2026-10-23T12:34:56Z"  # a day after T0: no refresh due
QB_VECTOR = "C8A2fmww9ohc-nyf6tcZpKvB6xziHZ1costZ05xjUI0"


# ---- fakes ----

class FakeResponse:
    def __init__(self, status=200, body=b"", headers=None, chunks=None, on_read=None):
        self.status_code = status
        self.headers = CaseInsensitiveDict(headers or {})
        self.body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.chunks = chunks
        self.on_read = on_read
        self.closed = False

    def iter_content(self, size):
        for chunk in self.chunks if self.chunks is not None else [self.body]:
            if self.on_read:
                self.on_read()
            yield chunk

    def close(self):
        self.closed = True


class FakeHTTP:
    """Answers requests from a script: each entry is a FakeResponse, an exception, or a callable(call)."""

    def __init__(self, *script):
        self.script = list(script)
        self.calls = []
        self.lock = threading.Lock()

    def request(self, method, url, headers=None, data=None, timeout=None, allow_redirects=True, stream=False):
        call = SimpleNamespace(method=method, url=url, headers=dict(headers or {}), data=data, timeout=timeout,
                               allow_redirects=allow_redirects, stream=stream)
        with self.lock:
            self.calls.append(call)
            if not self.script:
                raise AssertionError(f"unexpected request {method} {url}")
            item = self.script.pop(0)
        if callable(item) and not isinstance(item, FakeResponse):
            item = item(call)
        if isinstance(item, BaseException):
            raise item
        return item


def tokens():
    """Deterministic token source: install id (16 bytes), callback state (24), nonce (12)."""
    return lambda n: {16: INSTALL, 24: STATE, 12: NONCE}[n]


def make_host(tmp_path, *script, clock=None, **kwargs):
    http = FakeHTTP(*script)
    clock = clock or [T0]
    host = SignedSessionHost(tmp_path / "signed_sessions", http=http, clock=lambda: clock[0], token=tokens(),
                             sleep=kwargs.pop("sleep", lambda s: None), **kwargs)
    return host, http, clock


def session_body(sid=SID, secret=SECRET, expires=LATER):
    return {"session_id": sid, "session_secret": secret, "expires_at": expires}


def connected(tmp_path, provider="qb", *script, **kwargs):
    """A host whose `provider` got a session straight from bootstrap (the explicit Connect path)."""
    host, http, clock = make_host(tmp_path, FakeResponse(200, session_body()), *script, **kwargs)
    assert host.connect(provider)["state"] == "connected"
    return host, http, clock


def install(host, provider, sid, secret, expires=LATER):
    """Write a session the way another thread's exchange would (used inside fake-gateway handlers)."""
    scope = host._scopes[provider]
    with scope.lock:
        record = host._load_for_write(scope)
        record.session_id, record.session_secret, record.expires_at = sid, secret, expires
        host._save(scope, record)


def stored(host, provider):
    path = host.state_dir / ss.scope_filename(SCOPES[provider])
    return json.loads(path.read_text()) if path.exists() else None


def contract(status, code, origin, action="", **extra):
    return FakeResponse(status, {"code": code, "origin": origin, "action": action, **extra})


# ---- protocol vectors ----

def test_signature_matches_root_openssl_vector_and_ignores_query():
    headers = ss.signed_headers(SCOPES["qb"], SID, SECRET, "GET",
                                "https://api.zarz.moe/v2/qbz/track/search?q=must-not-sign-this-query", b"", T0, NONCE)
    assert headers == {
        "X-Zarz-Session": SID,
        "X-Zarz-Timestamp": "2026-10-22T12:34:56.789Z",
        "X-Zarz-Nonce": NONCE,
        "X-Zarz-Body-SHA256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "X-Zarz-Signature": QB_VECTOR,
        "X-Zarz-App-Version": "qobuz-web@1.2.21",
        "X-Zarz-Platform": "extension",
    }
    other_query = ss.signed_headers(SCOPES["qb"], SID, SECRET, "GET",
                                    "https://api.zarz.moe/v2/qbz/track/search?q=else&x=1", b"", T0, NONCE)
    assert other_query["X-Zarz-Signature"] == QB_VECTOR  # the query line is intentionally blank


def test_post_body_vectors_across_a_time_window_boundary():
    body = b'{"capability":"download_ticket","provider":"amazeamazeamaze","resource_hash":"abc"}'
    url = "https://api.zarz.moe/v2/tickets"
    last = ss.signed_headers(SCOPES["am"], "sess-am-1", "s3cr3t-ünicode", "POST", url, body,
                             1792672799999_000_000, "fedcba9876543210fedcba98")
    first = ss.signed_headers(SCOPES["am"], "sess-am-1", "s3cr3t-ünicode", "POST", url, body,
                              1792672800000_000_000, "fedcba9876543210fedcba98")
    assert last["X-Zarz-Body-SHA256"] == "a0ea3a0bd478489b48f70222ee398a09a173f7a74347f35cbbc61c522fb509f6"
    assert last["X-Zarz-Timestamp"] == "2026-10-22T12:39:59.999Z"  # window 5975575
    assert last["X-Zarz-Signature"] == "UIWpnB_EJUFwUo4yX3_S0oSab51VXWOB3WSsAXMSSew"
    assert first["X-Zarz-Timestamp"] == "2026-10-22T12:40:00.000Z"  # window 5975576
    assert first["X-Zarz-Signature"] == "1p_ZM0JdTq23GGTxHn6xGyphOBkr-jYfV_ksNwTrOYQ"
    assert first["X-Zarz-App-Version"] == "amzn@2.3.12"


def test_signature_depends_on_method_path_body_nonce_and_session():
    base = dict(config=SCOPES["qb"], session_id=SID, session_secret=SECRET, method="GET",
                url="https://api.zarz.moe/v2/qbz/track/search", body=b"", now_ns=T0, nonce=NONCE)
    assert ss.signed_headers(**base)["X-Zarz-Signature"] == QB_VECTOR
    for change in ({"method": "POST"}, {"url": "https://api.zarz.moe/v2/qbz/track/get"}, {"body": b"{}"},
                   {"nonce": "1" * 24}, {"session_id": "other"}, {"session_secret": "other"},
                   {"now_ns": T0 + 1_000_000}):
        assert ss.signed_headers(**{**base, **change})["X-Zarz-Signature"] != QB_VECTOR, change


@pytest.mark.parametrize("url", ["https://api.zarz.moe/v2/a%2Fb", "https://api.zarz.moe/v2/a b",
                                 "https://api.zarz.moe/v2/café", "https://api.zarz.moe", "https://api.zarz.moe/v2//x"])
def test_signed_path_outside_the_plain_charset_is_refused(url):
    with pytest.raises(ValueError):
        ss.signed_headers(SCOPES["qb"], SID, SECRET, "GET", url, b"", T0, NONCE)


def test_scopes_are_the_pinned_manifest_blocks_with_four_distinct_files():
    expected = {"am": ("amzn@2.3.12", "fbfdfb42df71b62a"), "dz": ("deezer@1.3.5", "57befc3493a9748e"),
                "qb": ("qobuz-web@1.2.21", "143dadcc99ab29c2"), "td": ("tidal-web@1.2.5", "f1889c8a7eb52c25")}
    assert set(SCOPES) == set(expected)
    for key, (version, digest) in expected.items():
        c = SCOPES[key]
        assert (c.namespace, c.base_url, c.app_version, c.platform, c.scheme_label, c.header_prefix,
                c.time_window) == ("zarz-v2", "https://api.zarz.moe/v2", version, "extension", "ZARZ-HMAC-V1",
                                   "X-Zarz-", 300)
        assert (c.bootstrap, c.challenge, c.exchange, c.refresh) == (
            "/bootstrap", "/challenge", "/session/exchange", "/session/refresh")
        assert ss.scope_filename(c) == f"zarz-v2-{digest}.json"


def test_parse_time_follows_the_go_fallback_parser():
    assert ss.parse_time("2026-10-22T12:34:56Z") == 1792672496 * S
    assert ss.parse_time(" 2026-10-22T12:34:56.789Z ") == 1792672496 * S + 789_000_000
    assert ss.parse_time("2026-10-22T12:34:56,5Z") == 1792672496 * S + 500_000_000
    assert ss.parse_time("2026-10-22T12:34:56.1234567891Z") == 1792672496 * S + 123_456_789
    assert ss.parse_time("2026-10-22T14:34:56+02:00") == 1792672496 * S
    assert ss.parse_time("2026-10-22T10:34:56-02:00") == 1792672496 * S
    assert ss.parse_time("2026-10-22T2:34:56Z") == 1792636496 * S  # one-digit hour
    assert ss.parse_time("2024-02-29T00:00:00Z") == 1709164800 * S
    for bad in ("2026-10-22 12:34:56Z", "2026-10-22t12:34:56Z", "2026-10-22T12:34:56", "2026-10-22T12:34:56.Z",
                "2026-10-22T12:34:60Z", "2026-02-30T00:00:00Z", "2026-13-01T00:00:00Z", "26-10-22T12:34:56Z",
                "2026-10-22T12:34:56+0200", "2026-10-22T12:34:56+25:00", "2026-10-22T12:34:56.1a2Z",
                "2026-10-22T12:34:٥٦Z", "", None, 5):
        assert ss.parse_time(bad) is None, bad


def test_retry_after_and_provider_delay():
    assert ss.retry_after("120", T0) == 120
    assert ss.retry_after("-5", T0) == 0
    assert ss.retry_after("Thu, 22 Oct 2026 12:35:56 GMT", 1792672496 * S) == 60
    assert ss.retry_after("soon", T0) == 0
    empty = ss.ErrorContract()
    assert ss.provider_delay("7", empty, T0) == 7
    assert ss.provider_delay("999", empty, T0) == 120
    assert ss.provider_delay(None, ss.ErrorContract(retry_after_seconds=9), T0) == 9
    assert ss.provider_delay(None, ss.ErrorContract(retry_after_seconds=900), T0) == 120
    assert ss.provider_delay("0", empty, T0) == 1


def test_error_contract_decoding_is_typed_and_case_insensitive():
    c = ss.ErrorContract.parse(b'{"Code":"provider_unavailable","ORIGIN":"Provider","retryable":true,'
                               b'"retry_mode":"Same_Operation","retry_after_seconds":3,"action":null}')
    assert (c.code, c.origin, c.retryable, c.retry_mode, c.retry_after_seconds) == (
        "PROVIDER_UNAVAILABLE", "provider", True, "same_operation", 3)
    assert c.provider_retry(503) and not c.provider_retry(500)
    for bad in (b'{"code":5}', b'{"retryable":"yes"}', b'{"retry_after_seconds":1.5}', b"[1]", b"nope",
                b'{"retry_after_seconds":NaN}', b'\xef\xbb\xbf{"code":"X"}'):
        assert ss.ErrorContract.parse(bad) == ss.ErrorContract(), bad


def test_object_fields_rejects_non_objects():
    assert ss.object_fields(b"null", ("a",)) == {}
    for bad in (b"[]", b"[[]]", b'"x"', b"1"):
        with pytest.raises(ValueError):
            ss.object_fields(bad, ("a",))


# ---- laziness and isolation ----

def test_no_disk_or_network_before_an_explicit_operation(tmp_path):
    host, http, _ = make_host(tmp_path)
    assert not host.state_dir.exists()
    assert host.status("qb") == {"provider": "qb", "state": "not_connected", "connected": False, "expires_at": "",
                                 "pending_expires_at": "", "app_version": "qobuz-web@1.2.21",
                                 "platform": "extension"}
    with pytest.raises(ConnectionRequired) as e:
        host.signed_json("qb", "POST", "/tickets", body={})
    assert e.value.reason == "not_connected"
    assert not host.state_dir.exists() and http.calls == []


def test_the_default_host_is_reefs_own_service_never_this_host(monkeypatch):
    from sources import provider_connections

    def refuse(*a, **k):
        raise AssertionError("the legacy host must not be built by the default seam")

    monkeypatch.setattr(ss.SignedSessionHost, "__init__", refuse)
    ss._default = None
    try:
        assert isinstance(ss.default_host(), provider_connections.ProviderConnections)
        assert ss.default_host() is ss.default_host() and not hasattr(ss.default_host(), "state_dir")
    finally:
        ss._default = None


def test_four_scopes_never_share_a_session(tmp_path):
    host, http, _ = connected(tmp_path, "am")
    for other in ("dz", "qb", "td"):
        assert host.status(other)["state"] == "not_connected"
        with pytest.raises(ConnectionRequired):
            host.signed_json(other, "POST", "/tickets", body={})
    assert len(http.calls) == 1
    http.script += [FakeResponse(200, session_body(f"sid-{p}", f"secret-{p}")) for p in ("dz", "qb", "td")]
    for p in ("dz", "qb", "td"):
        host.connect(p)
    files = sorted(f.name for f in host.state_dir.iterdir())
    assert files == sorted(ss.scope_filename(SCOPES[p]) for p in SCOPES)
    assert stored(host, "dz")["session_id"] == "sid-dz" and stored(host, "am")["session_id"] == SID
    host.clear("am")
    assert host.status("am")["state"] == "not_connected"
    assert all(host.status(p)["state"] == "connected" for p in ("dz", "qb", "td"))


def test_a_record_written_for_another_scope_is_not_a_session(tmp_path):
    host, _, _ = connected(tmp_path, "qb")
    path = host.state_dir / ss.scope_filename(SCOPES["qb"])
    data = json.loads(path.read_text())
    data["app_version"] = "qobuz-web@9.9.9"
    path.write_text(json.dumps(data))
    assert host.status("qb")["state"] == "not_connected"
    with pytest.raises(ConnectionRequired):
        host.signed_json("qb", "POST", "/tickets", body={})


# ---- connect / complete ----

def test_connect_challenge_then_complete_exchange(tmp_path):
    host, http, clock = make_host(tmp_path, FakeResponse(200, {"challenge_id": "chal-12345"}),
                                  FakeResponse(200, session_body()))
    result = host.connect("qb")
    assert http.calls[0].method == "GET" and http.calls[0].allow_redirects is False
    assert http.calls[0].url == ("https://api.zarz.moe/v2/bootstrap?app_version=qobuz-web%401.2.21"
                                 f"&install_id={INSTALL}")
    assert result["state"] == "pending" and result["pending_expires_at"] == "2026-10-22T12:44:56Z"
    assert result["auth_url"] == ("https://api.zarz.moe/v2/challenge?cb=reef%3A%2F%2Fsession-grant%3F"
                                  f"cb_version%3Dv2grant%26state%3D{STATE}&id=chal-12345")
    assert "auth_url" not in host.status("qb") and host.status("qb")["state"] == "pending"
    status = host.complete("qb", STATE, "grant-abc")
    exchange = http.calls[1]
    assert (exchange.method, exchange.url) == ("POST", "https://api.zarz.moe/v2/session/exchange")
    assert exchange.data == (b'{"app_version":"qobuz-web@1.2.21","grant":"grant-abc",'
                             b'"install_id":"' + INSTALL.encode() + b'","platform":"extension"}')
    assert exchange.headers["Content-Type"] == "application/json"
    assert status == {**host.status("qb"), "state": "connected", "connected": True, "expires_at": LATER}
    assert stored(host, "qb") == {"install_id": INSTALL, **session_body(), "namespace": "zarz-v2",
                                  "base_url": "https://api.zarz.moe/v2", "app_version": "qobuz-web@1.2.21",
                                  "platform": "extension"}


def test_server_auth_url_state_is_adopted_and_put_inside_the_callback(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, {
        "auth_url": "https://api.zarz.moe/verify?state=srv-state-1234&cb=mornye%3A%2F%2Fsession-grant"}),
        FakeResponse(200, session_body()))
    result = host.connect("dz")
    assert result["auth_url"] == ("https://api.zarz.moe/verify?cb=reef%3A%2F%2Fsession-grant%3Fcb_version%3D"
                                  "v2grant%26state%3Dsrv-state-1234&state=srv-state-1234")
    with pytest.raises(PendingStateError) as e:
        host.complete("dz", STATE, "g")
    assert e.value.reason == "state_mismatch"
    assert host.complete("dz", "srv-state-1234", "g")["connected"]


def test_challenge_url_without_state_gets_ours(tmp_path):
    host, _, _ = make_host(tmp_path, FakeResponse(200, {"challenge_url": "https://api.zarz.moe/v2/challenge?id=c1"}))
    assert host.connect("td")["auth_url"] == ("https://api.zarz.moe/v2/challenge?cb=reef%3A%2F%2Fsession-grant%3F"
                                              f"cb_version%3Dv2grant%26state%3D{STATE}&id=c1&state={STATE}")


@pytest.mark.parametrize("auth_url", [
    "https://evil.example/v2/challenge?id=1", "http://api.zarz.moe/v2/challenge", "https://u@api.zarz.moe/v2/c",
    "https://api.zarz.moe:8443/v2/c", "https://api.zarz.moe.evil.example/v2/c", "javascript:alert(1)",
    "https://api.zarz.moe/v2/c#frag", "https://api.zarz.moe/v2/c\\@evil.example", "https://api.zarz.moe/v2/c d"])
def test_verification_url_must_be_on_the_gateway(tmp_path, auth_url):
    host, _, _ = make_host(tmp_path, FakeResponse(200, {"auth_url": auth_url}))
    with pytest.raises(RequestRefused) as e:
        host.connect("qb")
    assert e.value.reason == "off_host"
    assert host.status("qb")["state"] == "not_connected"


@pytest.mark.parametrize("body", [{}, {"challenge_id": "x"}, {"challenge_id": "bad id with spaces"},
                                  {"session_id": "s", "session_secret": "k", "expires_at": "tomorrow"},
                                  {"session_id": 5}, [1, 2]])
def test_bootstrap_answers_that_are_neither_session_nor_challenge(tmp_path, body):
    host, _, _ = make_host(tmp_path, FakeResponse(200, body))
    with pytest.raises(ProtocolError):
        host.connect("qb")
    assert host.status("qb")["state"] == "not_connected"


def test_challenge_is_reused_for_180_seconds(tmp_path):
    host, http, clock = make_host(tmp_path, FakeResponse(200, {"challenge_id": "chal-11111"}),
                                  FakeResponse(200, {"challenge_id": "chal-22222"}))
    first = host.connect("qb")["auth_url"]
    clock[0] += 179 * S
    assert host.connect("qb")["auth_url"] == first and len(http.calls) == 1
    clock[0] += 2 * S
    assert "chal-22222" in host.connect("qb")["auth_url"] and len(http.calls) == 2


def test_connect_when_already_connected_makes_no_request(tmp_path):
    host, http, _ = connected(tmp_path)
    assert host.connect("qb")["state"] == "connected" and len(http.calls) == 1


def pending_host(tmp_path, *script, **kwargs):
    host, http, clock = make_host(tmp_path, FakeResponse(200, {"challenge_id": "chal-12345"}), *script, **kwargs)
    host.connect("qb")
    return host, http, clock


def test_callbacks_are_refused_before_any_network_call(tmp_path):
    host, http, clock = make_host(tmp_path)
    with pytest.raises(PendingStateError) as e:
        host.complete("qb", STATE, "g")
    assert e.value.reason == "no_pending"

    host, http, clock = pending_host(tmp_path)
    for state, grant, reason in ((STATE[:-1] + "0", "g", "state_mismatch"), ("", "g", "state_mismatch"),
                                 (STATE, "", "malformed"), (STATE, "a b", "malformed"), (STATE, None, "malformed"),
                                 (STATE, "x" * 5000, "malformed")):
        with pytest.raises(PendingStateError) as e:
            host.complete("qb", state, grant)
        assert e.value.reason == reason
    assert host.status("qb")["state"] == "pending"  # a wrong state does not burn the right one
    with pytest.raises(PendingStateError) as e:
        host.complete("dz", STATE, "g")  # another provider's scope has nothing pending
    assert e.value.reason == "no_pending"
    clock[0] += ss.PENDING_TTL_S * S
    with pytest.raises(PendingStateError) as e:
        host.complete("qb", STATE, "g")
    assert e.value.reason == "expired"
    assert host.status("qb")["state"] == "not_connected"
    assert len(http.calls) == 1  # the bootstrap only


def test_state_is_single_use_and_a_used_grant_is_a_replay(tmp_path):
    host, http, clock = pending_host(tmp_path, FakeResponse(200, session_body()))
    host.complete("qb", STATE, "grant-1")
    with pytest.raises(PendingStateError) as e:
        host.complete("qb", STATE, "grant-1")
    assert e.value.reason == "no_pending"
    http.script.append(contract(428, "VERIFY_REQUIRED", "gateway", "verify"))
    with pytest.raises(VerificationRequired):
        host.signed_json("qb", "POST", "/tickets", body={})
    http.script.append(FakeResponse(200, {"challenge_id": "chal-99999"}))
    host.connect("qb")
    with pytest.raises(PendingStateError) as e:
        host.complete("qb", STATE, "grant-1")
    assert e.value.reason == "replay"
    assert len(http.calls) == 4


def test_clear_cancels_a_pending_challenge(tmp_path):
    host, http, _ = pending_host(tmp_path)
    assert host.clear("qb")["state"] == "not_connected"
    with pytest.raises(PendingStateError) as e:
        host.complete("qb", STATE, "g")
    assert e.value.reason == "no_pending" and len(http.calls) == 1


def test_cancel_pending_drops_only_the_matching_challenge(tmp_path):
    host, http, _ = pending_host(tmp_path, FakeResponse(200, {"challenge_id": "chal-22222"}))
    for stale in (STATE[:-1] + "0", "", STATE + "x"):
        result = host.cancel_pending("qb", stale)
        assert result["cancelled"] is False and result["state"] == "pending"
    assert host.cancel_pending("dz", STATE)["cancelled"] is False  # another scope has nothing pending
    with pytest.raises(PendingStateError) as e:
        host.cancel_pending("qb", None)
    assert e.value.reason == "malformed"
    result = host.cancel_pending("qb", STATE)
    assert result["cancelled"] is True and result["state"] == "not_connected" and "auth_url" not in result
    assert host.cancel_pending("qb", STATE)["cancelled"] is False  # single use
    with pytest.raises(PendingStateError) as e:
        host.complete("qb", STATE, "g")  # the cancelled challenge's callback is refused before any network call
    assert e.value.reason == "no_pending"
    assert "chal-22222" in host.connect("qb")["auth_url"]  # the next Connect asks for a fresh challenge
    assert len(http.calls) == 2


def test_cancel_pending_keeps_a_connected_session_and_its_requests(tmp_path):
    host, http, _ = connected(tmp_path, "qb", FakeResponse(200, {"ok": True}))
    result = host.cancel_pending("qb", STATE)
    assert result["cancelled"] is False and result["state"] == "connected"
    assert stored(host, "qb")["session_secret"] == SECRET
    assert host.signed_json("qb", "POST", "/tickets", body={}) == {"ok": True}


def test_cancel_pending_does_not_supersede_a_request_in_flight(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body()))
    host.connect("qb")
    gate = Gate(FakeResponse(200, {"ok": True}))
    http.script.append(gate)
    t, box = run(host.signed_json, "qb", "POST", "/tickets", body={})
    assert gate.entered.wait(5)
    assert host.cancel_pending("qb", STATE)["cancelled"] is False
    gate.release.set()
    t.join(5)
    assert box == {"value": {"ok": True}}


def test_stale_cancel_cannot_cancel_a_newer_challenge_or_an_exchange(tmp_path):
    clock = [T0]
    host, http, _ = make_host(tmp_path, FakeResponse(200, {"challenge_id": "chal-11111"}), clock=clock)
    host.connect("qb")
    host.clear("qb")  # a newer generation: the old state may come back from a newer challenge
    http.script.append(FakeResponse(200, {"auth_url": "https://api.zarz.moe/v2/verify?state=newer-state-1"}))
    assert host.connect("qb")["state"] == "pending"
    assert host.cancel_pending("qb", STATE)["cancelled"] is False
    assert host.status("qb")["state"] == "pending"
    gate = Gate(FakeResponse(200, session_body()))
    http.script.append(gate)
    t, box = run(host.complete, "qb", "newer-state-1", "grant-1")
    assert gate.entered.wait(5)
    assert host.cancel_pending("qb", "newer-state-1")["cancelled"] is False  # complete() already used it
    gate.release.set()
    t.join(5)
    assert box["value"]["state"] == "connected" and host.status("qb")["connected"]


def test_cancel_pending_writes_and_sends_nothing(tmp_path):
    host, http, _ = make_host(tmp_path)
    assert host.cancel_pending("am", STATE) == {**host.status("am"), "cancelled": False}
    assert not host.state_dir.exists() and http.calls == []


def test_exchange_retries_429_then_reports_typed_errors(tmp_path):
    slept = []
    host, http, _ = pending_host(tmp_path, FakeResponse(429, b"", {"Retry-After": "2"}),
                                 FakeResponse(429, b""), FakeResponse(200, session_body()), sleep=slept.append)
    assert host.complete("qb", STATE, "g")["connected"] and slept == [2, 1]
    host, http, _ = pending_host(tmp_path / "b", FakeResponse(400, {"code": "grant_invalid", "error": "nope"}))
    with pytest.raises(GatewayError) as e:
        host.complete("qb", STATE, "g")
    assert (e.value.status, e.value.gateway_code) == (400, "GRANT_INVALID")
    assert host.status("qb")["state"] == "not_connected"
    host, http, _ = pending_host(tmp_path / "c", FakeResponse(200, {"session_id": "only"}))
    with pytest.raises(ProtocolError):
        host.complete("qb", STATE, "g")


# ---- signed requests ----

def test_signed_json_sends_the_exact_signed_request(tmp_path):
    host, http, _ = connected(tmp_path, "qb", FakeResponse(200, {"tracks": {"items": []}}))
    answer = host.signed_json("qb", "get", "/qbz/track/search", query={"query": "a b&c", "limit": 5})
    call = http.calls[1]
    assert answer == {"tracks": {"items": []}}
    assert call.url == "https://api.zarz.moe/v2/qbz/track/search?query=a%20b%26c&limit=5"
    assert call.data is None and call.allow_redirects is False and call.stream is True
    assert call.headers["X-Zarz-Signature"] == QB_VECTOR  # same as the vector: the query is not signed
    assert call.headers["X-Zarz-Session"] == SID and "Content-Type" not in call.headers
    assert call.headers["User-Agent"] == "Reef/qobuz-web@1.2.21" and call.headers["Accept"] == "application/json"
    assert max(call.timeout) <= 15


def test_ticket_header_is_the_only_caller_header(tmp_path):
    host, http, _ = connected(tmp_path, "am", FakeResponse(200, {"ok": True}))
    host.signed_json("am", "POST", "/dl/amazeamazeamaze", body={"asin": "B0", "codec": "flac"},
                     headers={"x-zarz-ticket": "tkt_123"})
    call = http.calls[1]
    assert call.data == b'{"asin":"B0","codec":"flac"}' and call.headers["X-Zarz-Ticket"] == "tkt_123"
    assert call.headers["Content-Type"] == "application/json"
    # sha256 of exactly the bytes sent (shasum -a 256)
    assert call.headers["X-Zarz-Body-SHA256"] == "46397119c89f45dc9a90078647b960593cb5872eb86bd3fc5fd2aed1123e9628"


@pytest.mark.parametrize("provider,method,path,kwargs", [
    ("am", "GET", "/qbz/track/search", {}),  # another provider's route
    ("qb", "POST", "/qbz/track/search", {}),  # wrong method
    ("qb", "GET", "/qbz/track/delete", {}),
    ("dz", "POST", "/dl/tid", {}),
    ("td", "POST", "https://evil.example/dl/tid", {}),
    ("td", "POST", "/dl/tid/../../x", {}),
    ("td", "POST", "//evil.example/dl/tid", {}),
    ("td", "POST", "/session/refresh", {}),
    ("td", "GET", "/bootstrap", {}),
    ("td", "POST", "/dl/tid", {"headers": {"X-Zarz-Signature": "forged"}}),
    ("td", "POST", "/dl/tid", {"headers": {"Host": "evil.example"}}),
    ("td", "POST", "/dl/tid", {"headers": {"X-Zarz-Ticket": "a\r\nX: y"}}),
    ("qb", "GET", "/qbz/track/get", {"body": {"x": 1}}),
    ("qb", "GET", "/qbz/track/get", {"query": {"a b": "1"}}),
    ("qb", "GET", "/qbz/track/get", {"query": {"a": True}}),
    ("td", "POST", "/dl/tid", {"body": {"x": float("nan")}}),
    ("td", "POST", "/dl/tid", {"body": {"x": "y" * 70000}}),
])
def test_requests_outside_the_allowlist_are_refused_before_network(tmp_path, provider, method, path, kwargs):
    host, http, _ = connected(tmp_path, provider)
    with pytest.raises(RequestRefused):
        host.signed_json(provider, method, path, **kwargs)
    assert len(http.calls) == 1


def test_redirects_are_refused(tmp_path):
    host, http, _ = connected(tmp_path, "td", FakeResponse(302, b"", {"Location": "https://evil.example/"}))
    with pytest.raises(RequestRefused) as e:
        host.signed_json("td", "POST", "/dl/tid", body={})
    assert e.value.reason == "redirect" and len(http.calls) == 2


def test_oversized_answers_are_refused(tmp_path):
    big = ss._RESPONSE_MAX + 1
    host, http, _ = connected(tmp_path, "td", FakeResponse(200, b"{}", {"Content-Length": str(big)}),
                              FakeResponse(200, chunks=[b"x" * 65536] * (big // 65536 + 1)))
    for _ in range(2):
        with pytest.raises(RequestRefused) as e:
            host.signed_json("td", "POST", "/dl/tid", body={})
        assert e.value.reason == "size"


def test_network_failures_and_bad_json_are_typed(tmp_path):
    host, http, _ = connected(tmp_path, "td", requests.ConnectionError("boom"), requests.ReadTimeout("slow"),
                              FakeResponse(200, b"<html>"))
    with pytest.raises(NetworkError):
        host.signed_json("td", "POST", "/dl/tid", body={})
    with pytest.raises(DeadlineExceeded):
        host.signed_json("td", "POST", "/dl/tid", body={})
    with pytest.raises(ProtocolError):
        host.signed_json("td", "POST", "/dl/tid", body={})


def test_deadline_and_cancel_bound_an_operation(tmp_path):
    mono = [100.0]
    host, http, _ = connected(tmp_path, "td", monotonic=lambda: mono[0])
    http.script.append(FakeResponse(200, chunks=[b"{", b"}"], on_read=lambda: mono.__setitem__(0, mono[0] + 20)))
    with pytest.raises(DeadlineExceeded):
        host.signed_json("td", "POST", "/dl/tid", body={}, deadline_s=30)
    cancel = threading.Event()
    cancel.set()
    with pytest.raises(Cancelled):
        host.signed_json("td", "POST", "/dl/tid", body={}, cancel=cancel)
    assert len(http.calls) == 2
    cancel = threading.Event()
    unavailable = contract(503, "PROVIDER_UNAVAILABLE", "provider", retryable=True, retry_mode="same_operation")
    http.script.append(unavailable)
    host._sleep = lambda s: cancel.set()
    with pytest.raises(Cancelled):
        host.signed_json("td", "POST", "/dl/tid", body={}, cancel=cancel)


def test_provider_503_same_operation_is_retried_twice(tmp_path):
    slept = []

    def unavailable(**headers):
        r = contract(503, "PROVIDER_UNAVAILABLE", "provider", retryable=True, retry_mode="same_operation",
                     retry_after_seconds=3)
        r.headers.update(headers)
        return r

    host, http, _ = connected(tmp_path, "dz", unavailable(**{"Retry-After": "2"}), unavailable(),
                              FakeResponse(200, {"ok": 1}), sleep=slept.append)
    assert host.signed_json("dz", "POST", "/dl/dzr", body={}) == {"ok": 1} and slept == [2, 3]
    http.script += [unavailable(), unavailable(), unavailable()]
    with pytest.raises(ProviderUnavailable) as e:
        host.signed_json("dz", "POST", "/dl/dzr", body={})
    assert e.value.retryable and e.value.retry_mode == "same_operation" and e.value.retry_after == 3
    http.script.append(unavailable(**{"Retry-After": "100"}))  # longer than the time left: report, don't sleep
    with pytest.raises(ProviderUnavailable):
        host.signed_json("dz", "POST", "/dl/dzr", body={}, deadline_s=10)
    http.script.append(contract(503, "PROVIDER_UNAVAILABLE", "provider", retryable=False))
    with pytest.raises(GatewayError) as e:
        host.signed_json("dz", "POST", "/dl/dzr", body={})
    assert type(e.value) is GatewayError and len(http.calls) == 9


def test_401_session_invalid_clears_the_session(tmp_path):
    host, http, _ = connected(tmp_path, "qb", contract(401, "SESSION_INVALID", "gateway", "bootstrap_session"))
    with pytest.raises(ConnectionRequired) as e:
        host.signed_json("qb", "POST", "/tickets", body={})
    assert type(e.value) is ConnectionRequired and e.value.reason == "invalid"
    assert "session_secret" not in stored(host, "qb") and host.status("qb")["state"] == "not_connected"
    assert len(http.calls) == 2  # no automatic bootstrap


def test_428_blocks_the_session_until_connect(tmp_path):
    host, http, _ = connected(tmp_path, "qb", contract(428, "VERIFY_REQUIRED", "gateway", "verify"),
                              FakeResponse(200, {"challenge_id": "chal-55555"}))
    with pytest.raises(VerificationRequired):
        host.signed_json("qb", "POST", "/tickets", body={})
    assert host.status("qb")["state"] == "verification_required"
    with pytest.raises(VerificationRequired):
        host.signed_json("qb", "POST", "/tickets", body={})
    assert len(http.calls) == 2
    assert host.connect("qb")["state"] == "pending" and len(http.calls) == 3


def test_403_request_auth_invalid_is_not_retried_on_the_same_session(tmp_path):
    host, http, _ = connected(tmp_path, "qb", contract(403, "REQUEST_AUTH_INVALID", "gateway"))
    with pytest.raises(GatewayError) as e:
        host.signed_json("qb", "POST", "/tickets", body={})
    assert (e.value.status, e.value.gateway_code) == (403, "REQUEST_AUTH_INVALID") and len(http.calls) == 2


def test_old_401_retries_once_with_a_newer_session(tmp_path):
    host, http, _ = connected(tmp_path, "qb")

    def stale(call):
        install(host, "qb", "sid-new", "secret-new")  # a grant landed while this request was out
        return contract(401, "SESSION_INVALID", "gateway", "bootstrap_session")

    http.script += [stale, FakeResponse(200, {"ok": 1})]
    assert host.signed_json("qb", "POST", "/tickets", body={}) == {"ok": 1}
    assert [c.headers["X-Zarz-Session"] for c in http.calls[1:]] == [SID, "sid-new"]
    assert stored(host, "qb")["session_id"] == "sid-new"  # the old 401 did not clear the new session


# ---- refresh ----

SOON = "2026-10-22T13:04:56Z"  # 30 minutes after T0: refresh due


def test_refresh_before_expiry_then_request_with_the_new_session(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body(expires=SOON)),
                              FakeResponse(200, session_body("sid-2", "secret-2", LATER)), FakeResponse(200, {}))
    host.connect("qb")
    host.signed_json("qb", "POST", "/tickets", body={})
    refresh, request = http.calls[1], http.calls[2]
    assert (refresh.method, refresh.url) == ("POST", "https://api.zarz.moe/v2/session/refresh")
    assert refresh.data == b'{"install_id":"' + INSTALL.encode() + b'"}' and refresh.headers["X-Zarz-Session"] == SID
    assert request.headers["X-Zarz-Session"] == "sid-2"
    assert stored(host, "qb")["expires_at"] == LATER


def test_failed_refresh_keeps_the_still_valid_session(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body(expires=SOON)), FakeResponse(500, b"x"),
                              FakeResponse(200, {"ok": 1}))
    host.connect("qb")
    assert host.signed_json("qb", "POST", "/tickets", body={}) == {"ok": 1}
    assert http.calls[2].headers["X-Zarz-Session"] == SID


def test_stale_refresh_does_not_overwrite_a_newer_grant(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body(expires=SOON)))
    host.connect("qb")

    def refresh(call):
        install(host, "qb", "sid-grant", "secret-grant")
        return FakeResponse(200, session_body("sid-refresh", "secret-refresh"))

    http.script += [refresh, FakeResponse(200, {})]
    host.signed_json("qb", "POST", "/tickets", body={})
    assert stored(host, "qb")["session_id"] == "sid-grant"
    assert http.calls[2].headers["X-Zarz-Session"] == "sid-grant"


def test_expired_and_malformed_sessions_are_never_connected(tmp_path):
    clock = [T0]
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body(expires=SOON)), clock=clock)
    host.connect("qb")
    clock[0] += 3600 * S
    assert host.status("qb")["state"] == "expired" and not host.status("qb")["connected"]
    with pytest.raises(ConnectionRequired) as e:
        host.signed_json("qb", "POST", "/tickets", body={})
    assert e.value.reason == "expired" and "session_secret" not in stored(host, "qb")
    path = host.state_dir / ss.scope_filename(SCOPES["qb"])
    data = {**stored(host, "qb"), "session_id": "s", "session_secret": "k"}
    for expires in ({}, {"expires_at": "never"}, {"expires_at": ""}):
        path.write_text(json.dumps({**data, **expires}))
        os.chmod(path, 0o600)
        assert host.status("qb")["state"] == "expired"
        with pytest.raises(ConnectionRequired):
            host.signed_json("qb", "POST", "/tickets", body={})
    assert len(http.calls) == 1


# ---- persistence ----

def test_store_is_private_and_written_atomically(tmp_path):
    host, _, _ = connected(tmp_path)
    path = host.state_dir / ss.scope_filename(SCOPES["qb"])
    assert os.stat(host.state_dir).st_mode & 0o777 == 0o700
    assert os.stat(path).st_mode & 0o777 == 0o600
    assert [p.name for p in host.state_dir.iterdir()] == [path.name]  # no temp file left behind


def test_failed_write_keeps_the_old_record_and_leaves_no_temp_file(tmp_path, monkeypatch):
    host, http, _ = connected(tmp_path)
    before = stored(host, "qb")

    def broken(*a, **k):
        raise OSError("disk full")

    monkeypatch.setattr(ss.os, "rename", broken)
    with pytest.raises(StoreError):
        host.clear("qb")
    monkeypatch.undo()
    assert stored(host, "qb") == before and len(list(host.state_dir.iterdir())) == 1


@pytest.mark.parametrize("break_it", ["dir_mode", "dir_symlink", "file_symlink", "file_mode", "file_big",
                                      "file_json", "file_types", "file_dir"])
def test_unsafe_or_malformed_store_is_refused(tmp_path, break_it):
    host, http, _ = connected(tmp_path)
    path = host.state_dir / ss.scope_filename(SCOPES["qb"])
    if break_it == "dir_mode":
        os.chmod(host.state_dir, 0o755)
    elif break_it == "dir_symlink":
        real = tmp_path / "real"
        host.state_dir.rename(real)
        host.state_dir.symlink_to(real)
    elif break_it == "file_symlink":
        target = tmp_path / "elsewhere.json"
        path.rename(target)
        path.symlink_to(target)
    elif break_it == "file_mode":
        os.chmod(path, 0o644)
    elif break_it == "file_big":
        path.write_text(json.dumps({"install_id": "x" * (ss._RECORD_MAX + 10)}))
    elif break_it == "file_json":
        path.write_text("{not json")
    elif break_it == "file_types":
        path.write_text(json.dumps({"session_id": 5}))
    elif break_it == "file_dir":
        path.unlink()
        path.mkdir()
    status = host.status("qb")
    assert status["state"] == "unavailable" and not status["connected"]
    with pytest.raises(StoreError):
        host.signed_json("qb", "POST", "/tickets", body={})
    with pytest.raises(StoreError):
        host.connect("qb")
    assert len(http.calls) == 1


@pytest.mark.parametrize("swapped", [False, True], ids=["fifo", "fifo_after_check"])
def test_a_fifo_record_is_refused_without_blocking(tmp_path, monkeypatch, swapped):
    host, http, _ = connected(tmp_path)
    path = host.state_dir / ss.scope_filename(SCOPES["qb"])
    path.unlink()
    os.mkfifo(path, 0o600)  # owner-only, like a real record: only its type is wrong
    if swapped:  # the FIFO replaces the file between the type check and the open
        real_stat = os.stat

        def looks_regular(name, *, dir_fd=None, follow_symlinks=True):
            st = real_stat(name, dir_fd=dir_fd, follow_symlinks=follow_symlinks)
            return st if dir_fd is None else os.stat_result((stat.S_IFREG | 0o600, *tuple(st)[1:]))

        monkeypatch.setattr(ss.os, "stat", looks_regular)
    reader, box = run(host.status, "qb")
    reader.join(5)
    blocked = reader.is_alive()
    if blocked:  # let the stuck reader go so the test fails instead of hanging
        os.close(os.open(path, os.O_WRONLY | os.O_NONBLOCK))
        reader.join(5)
    assert not blocked
    assert box["value"]["state"] == "unavailable" and box["value"]["error"] == "store_file"
    with pytest.raises(StoreError):
        host.signed_json("qb", "POST", "/tickets", body={})
    with pytest.raises(StoreError):
        host.connect("qb")
    assert len(http.calls) == 1


# ---- races ----

class Gate:
    """Hold a fake-gateway answer until the test releases it."""

    def __init__(self, response, before=None):
        self.response, self.before = response, before
        self.entered, self.release = threading.Event(), threading.Event()

    def __call__(self, call):
        self.entered.set()
        assert self.release.wait(5)
        if self.before:
            self.before()
        return self.response


def run(fn, *args, **kwargs):
    box = {}

    def target():
        try:
            box["value"] = fn(*args, **kwargs)
        except Exception as e:
            box["error"] = e

    t = threading.Thread(target=target)
    t.start()
    return t, box


def test_concurrent_connects_share_one_bootstrap(tmp_path):
    gate = Gate(FakeResponse(200, {"challenge_id": "chal-12345"}))
    host, http, _ = make_host(tmp_path, gate)
    first, a = run(host.connect, "qb")
    assert gate.entered.wait(5)
    second, b = run(host.connect, "qb")
    time.sleep(0.1)
    gate.release.set()
    first.join(5), second.join(5)
    assert a["value"]["auth_url"] == b["value"]["auth_url"] and len(http.calls) == 1


def test_clear_during_bootstrap_drops_its_answer(tmp_path):
    host, http, _ = make_host(tmp_path)
    http.script.append(lambda call: (host.clear("qb"), FakeResponse(200, session_body()))[1])
    with pytest.raises(Superseded):
        host.connect("qb")
    assert host.status("qb")["state"] == "not_connected" and "session_secret" not in stored(host, "qb")


def test_clear_during_exchange_cannot_restore_the_session(tmp_path):
    host, http, _ = pending_host(tmp_path)
    http.script.append(lambda call: (host.clear("qb"), FakeResponse(200, session_body()))[1])
    with pytest.raises(Superseded):
        host.complete("qb", STATE, "g")
    assert host.status("qb")["state"] == "not_connected" and "session_secret" not in stored(host, "qb")


def test_clear_during_refresh_wins(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body(expires=SOON)))
    host.connect("qb")
    http.script.append(lambda call: (host.clear("qb"), FakeResponse(200, session_body("sid-r", "secret-r")))[1])
    with pytest.raises(Superseded):
        host.signed_json("qb", "POST", "/tickets", body={})
    assert "session_secret" not in stored(host, "qb") and len(http.calls) == 2


def test_clear_and_reconnect_during_refresh_sends_nothing_more(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body(expires=SOON)))
    host.connect("qb")

    def refresh(call):
        host.clear("qb")
        install(host, "qb", "sid-new", "secret-new")  # the owner connected again while the refresh was out
        return FakeResponse(200, session_body("sid-r", "secret-r"))

    http.script.append(refresh)
    with pytest.raises(Superseded):
        host.signed_json("qb", "POST", "/tickets", body={})
    assert len(http.calls) == 2 and stored(host, "qb")["session_id"] == "sid-new"


def test_a_success_that_lands_after_clear_is_superseded(tmp_path):
    host, http, _ = connected(tmp_path)
    http.script.append(lambda call: (host.clear("qb"), FakeResponse(200, {"fixture": "old-session-payload"}))[1])
    with pytest.raises(Superseded):
        host.signed_json("qb", "GET", "/qbz/track/get", query={"track_id": "1"})
    assert host.status("qb")["state"] == "not_connected" and len(http.calls) == 2


@pytest.mark.parametrize("answer", [
    FakeResponse(200, {"fixture": "old-session-payload"}),
    contract(401, "SESSION_INVALID", "gateway", "bootstrap_session"),
    contract(428, "VERIFY_REQUIRED", "gateway", "verify"),
], ids=["200", "401", "428"])
def test_clear_then_reconnect_to_the_same_session_does_not_revive_an_old_request(tmp_path, answer):
    host, http, _ = connected(tmp_path)

    def same_again(call):
        host.clear("qb")
        install(host, "qb", SID, SECRET)  # same id and secret: only the clear generation tells them apart
        return answer

    http.script.append(same_again)
    with pytest.raises(Superseded):
        host.signed_json("qb", "POST", "/tickets", body={})
    assert stored(host, "qb")["session_id"] == SID and host.status("qb")["state"] == "connected"
    assert len(http.calls) == 2


@pytest.mark.parametrize("answer,reconnect", [
    (contract(503, "PROVIDER_UNAVAILABLE", "provider", retryable=True, retry_mode="same_operation"), False),
    (contract(401, "SESSION_INVALID", "gateway", "bootstrap_session"), True),
    (contract(403, "REQUEST_AUTH_INVALID", "gateway"), True),
], ids=["503", "401", "403"])
def test_no_retry_after_clear(tmp_path, answer, reconnect):
    host, http, _ = connected(tmp_path)

    def cleared(call):
        host.clear("qb")
        if reconnect:
            install(host, "qb", "sid-new", "secret-new")
        return answer

    http.script.append(cleared)
    with pytest.raises(Superseded):
        host.signed_json("qb", "POST", "/tickets", body={})
    assert len(http.calls) == 2  # no retry, neither with the cleared session nor with the new one
    assert stored(host, "qb").get("session_id", "") == ("sid-new" if reconnect else "")


def test_no_bootstrap_or_exchange_retry_after_clear(tmp_path):
    host, http, _ = make_host(tmp_path)
    http.script.append(lambda call: (host.clear("qb"), requests.ConnectionError("down"))[1])
    with pytest.raises(Superseded):
        host.connect("qb")
    assert len(http.calls) == 1
    host, http, _ = pending_host(tmp_path / "b")
    http.script.append(lambda call: (host.clear("qb"), FakeResponse(429, b"", {"Retry-After": "1"}))[1])
    with pytest.raises(Superseded):
        host.complete("qb", STATE, "g")
    assert len(http.calls) == 2 and host.status("qb")["state"] == "not_connected"


class CancelAtEnd(FakeResponse):
    """Sets `cancel` once the body has been read to its end: after the last chunk, or at once when it is empty."""

    def __init__(self, cancel, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.cancel = cancel

    def iter_content(self, size):
        yield from super().iter_content(size)
        self.cancel.set()


@pytest.mark.parametrize("answer", [session_body(), {"challenge_id": "chal-12345"}], ids=["session", "challenge"])
def test_connect_cancelled_with_the_last_chunk_publishes_nothing(tmp_path, answer):
    cancel = threading.Event()
    host, http, _ = make_host(tmp_path, CancelAtEnd(cancel, 200, answer))
    with pytest.raises(Cancelled):
        host.connect("qb", cancel=cancel)
    assert host.status("qb")["state"] == "not_connected" and "session_secret" not in stored(host, "qb")
    assert host._scopes["qb"].pending is None


def test_complete_cancelled_with_the_last_chunk_stores_nothing(tmp_path):
    cancel = threading.Event()
    host, http, _ = pending_host(tmp_path)
    http.script.append(CancelAtEnd(cancel, 200, session_body()))
    with pytest.raises(Cancelled):
        host.complete("qb", STATE, "g", cancel=cancel)
    assert "session_secret" not in stored(host, "qb") and not host.status("qb")["connected"]


def test_signed_json_cancelled_with_an_empty_body_returns_nothing(tmp_path):
    cancel = threading.Event()
    host, http, _ = connected(tmp_path)
    http.script.append(CancelAtEnd(cancel, 200, chunks=[]))
    with pytest.raises(Cancelled):
        host.signed_json("qb", "POST", "/tickets", body={}, cancel=cancel)


def test_an_older_exchange_keeps_a_newer_challenge_which_then_completes(tmp_path):
    host, http, _ = pending_host(tmp_path)
    started = {}

    def exchange(call):
        # The owner clicked Connect again while the first grant was out: a second challenge is now pending.
        host._token = lambda n: {16: INSTALL, 24: "second-state-0001", 12: NONCE}[n]
        http.script.append(FakeResponse(200, {"challenge_id": "chal-22222"}))
        started.update(host.connect("qb"))
        return FakeResponse(200, session_body("sid-old", "secret-old"))

    http.script.append(exchange)
    assert host.complete("qb", STATE, "grant-old")["connected"] and started["state"] == "pending"
    pending = host._scopes["qb"].pending
    assert pending is not None and pending.state == "second-state-0001"
    http.script.append(FakeResponse(200, session_body("sid-new", "secret-new")))
    assert host.complete("qb", "second-state-0001", "grant-new")["connected"]
    assert stored(host, "qb")["session_id"] == "sid-new" and host._scopes["qb"].pending is None


def test_an_older_exchange_keeps_a_newer_sessions_verify_block(tmp_path):
    host, http, _ = pending_host(tmp_path)

    def exchange(call):
        install(host, "qb", "sid-new", "secret-new")  # a newer session landed and the gateway wants it verified
        http.script.append(contract(428, "VERIFY_REQUIRED", "gateway", "verify"))
        with pytest.raises(VerificationRequired):
            host.signed_json("qb", "POST", "/tickets", body={})
        return FakeResponse(200, session_body("sid-old", "secret-old"))

    http.script.append(exchange)
    assert host.complete("qb", STATE, "grant-old")["state"] == "verification_required"
    assert stored(host, "qb")["session_id"] == "sid-new"
    with pytest.raises(VerificationRequired):
        host.signed_json("qb", "POST", "/tickets", body={})
    assert len(http.calls) == 3


def test_concurrent_refreshes_share_one_request(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body(expires=SOON)))
    host.connect("qb")
    gate = Gate(FakeResponse(200, session_body("sid-2", "secret-2")))
    http.script += [gate, FakeResponse(200, {}), FakeResponse(200, {})]
    first, a = run(host.signed_json, "qb", "POST", "/tickets", body={})
    assert gate.entered.wait(5)
    second, b = run(host.signed_json, "qb", "POST", "/tickets", body={})
    time.sleep(0.1)
    gate.release.set()
    first.join(5), second.join(5)
    assert a == {"value": {}} and b == {"value": {}}
    assert [c.url.rsplit("/", 1)[1] for c in http.calls[1:]] == ["refresh", "tickets", "tickets"]
    assert all(c.headers["X-Zarz-Session"] == "sid-2" for c in http.calls[2:])


def test_duplicate_callback_while_exchanging_is_refused(tmp_path):
    gate = Gate(FakeResponse(200, session_body()))
    host, http, _ = pending_host(tmp_path, gate)
    first, a = run(host.complete, "qb", STATE, "g")
    assert gate.entered.wait(5)
    with pytest.raises(PendingStateError) as e:
        host.complete("qb", STATE, "g")
    assert e.value.reason == "no_pending"
    gate.release.set()
    first.join(5)
    assert a["value"]["connected"] and len(http.calls) == 2


def test_serial_grants_the_later_one_wins(tmp_path):
    gate = Gate(FakeResponse(200, session_body("sid-A", "secret-A")))
    host, http, _ = pending_host(tmp_path, gate)
    first, a = run(host.complete, "qb", STATE, "grant-A")
    assert gate.entered.wait(5)
    # The owner clicked Connect again while A was out: a new challenge and a second grant.
    http.script += [FakeResponse(200, {"challenge_id": "chal-22222", "auth_url": ""}),
                    FakeResponse(200, session_body("sid-B", "secret-B"))]
    host._token = lambda n: {16: INSTALL, 24: "second-state-0001", 12: NONCE}[n]
    host._clock = lambda: T0 + 200 * S
    assert host.connect("qb")["state"] == "pending"
    second, b = run(host.complete, "qb", "second-state-0001", "grant-B")
    time.sleep(0.1)
    assert len(http.calls) == 3  # B waits for A's exchange
    gate.release.set()
    first.join(5), second.join(5)
    assert a["value"]["connected"] and b["value"]["connected"]
    grants = [json.loads(c.data)["grant"] for c in http.calls if c.url.endswith("/session/exchange")]
    assert grants == ["grant-A", "grant-B"] and stored(host, "qb")["session_id"] == "sid-B"


def test_late_grant_after_clear_and_reconnect_does_not_win(tmp_path):
    gate = Gate(FakeResponse(200, session_body("sid-old", "secret-old")))
    host, http, _ = pending_host(tmp_path, gate)
    first, a = run(host.complete, "qb", STATE, "grant-old")
    assert gate.entered.wait(5)
    host.clear("qb")
    gate.release.set()
    first.join(5)
    assert isinstance(a["error"], Superseded) and host.status("qb")["state"] == "not_connected"


# ---- secrets never leave the host ----

def test_secrets_never_appear_in_results_errors_or_logs(tmp_path, caplog):
    secret, sid, grant = "TOPSECRET-k3y-material", "SESSIONID-77", "GRANT-one-time-99"
    outputs = []
    caplog.set_level(logging.DEBUG)
    host, http, clock = make_host(tmp_path, FakeResponse(200, {"challenge_id": "chal-12345"}),
                                  FakeResponse(200, session_body(sid, secret)))
    outputs += [host.connect("qb"), host.complete("qb", STATE, grant), host.status("qb")]
    leaky = {"error": f"bad {secret} {grant} {sid}", "code": "X", "origin": "gateway"}
    http.script += [FakeResponse(500, leaky), contract(428, "VERIFY_REQUIRED", "gateway", "verify"),
                    requests.ConnectionError(f"https://api.zarz.moe/v2/bootstrap?install_id={INSTALL}"),
                    requests.ConnectionError(f"https://api.zarz.moe/v2/bootstrap?install_id={INSTALL}")]
    for call in (lambda: host.signed_json("qb", "POST", "/tickets", body={}),
                 lambda: host.signed_json("qb", "POST", "/tickets", body={}),
                 lambda: host.connect("qb"),
                 lambda: host.complete("qb", "wrong-state", grant),
                 lambda: host.signed_json("qb", "POST", "/tickets", headers={"X-Zarz-Signature": secret})):
        with pytest.raises(ss.SignedSessionError) as e:
            call()
        outputs += [str(e.value), repr(e.value), e.value.args, e.value.to_dict()]
    outputs += [host.clear("qb"), repr(host._scopes["qb"])]
    text = json.dumps(outputs, default=repr) + caplog.text
    for value in (secret, sid, grant, INSTALL):
        assert value not in text


def test_record_repr_hides_the_secret():
    record = ss._Record(session_id="sid", session_secret="hidden-secret", expires_at=LATER)
    assert "hidden-secret" not in repr(record)
