"""Connections API (connection_api.py), offline: a recording fake host, or the retired legacy host with a scripted
gateway (an injected test host only: production's default is Reef's own service, tests/test_provider_connections.py
and tests/test_tidal_direct_integration.py). Only TIDAL may hand out a sign-in page, and only TIDAL's exact official
authorize URL; no route forwards a legacy grant or touches another host's pending verification.

The blueprint is registered on a fresh Flask app with the app's own cross-site guard (`app.refuse_cross_site`), so
these tests see what the real app will once it registers the blueprint, without editing app.py."""
import json
import logging

import pytest
from flask import Flask

import app
import connection_api
from sources import signed_session as ss
from sources import tidal_direct as td
from tests.test_signed_session import INSTALL, SECRET, SID, STATE, FakeResponse, make_host, session_body

TAILNET = "100.78.71.110:5274"
AUTH = ("https://api.zarz.moe/v2/challenge?cb=reef%3A%2F%2Fsession-grant%3Fcb_version%3Dv2grant%26state%3D"
        f"{STATE}&id=chal-12345")
GRANT = "grant-abc.DEF_123~x"
STATE43 = "S" * 22 + "t-a_e" + "x" * 16       # an oauth_state: 43 base64url characters
CHALLENGE = "C" * 43
CLIENT = "reef-client.ID_1~"
CODE = "code-abc.DEF_123~x!"
OFFICIAL = td.authorize_url(CLIENT, STATE43, CHALLENGE)
SERVICE = {"connection_service": "reef-direct-v1"}


def row_of(key, state, error=None, **extra):
    """The exact public row for `key` in `state` (TIDAL's carries playback: unverified)."""
    row = {"key": key, "name": connection_api.PROVIDERS[key], "state": state, "connected": state == "connected",
           "expires_at": "", "pending_expires_at": "", **SERVICE,
           "authorization": "linked" if key == "td" and state == "connected" else "none"}
    if key == "td":
        row["playback"] = "unverified"
    if error:
        row["error"] = error
    return {**row, **extra}


class FakeHost:
    """Records every call; answers from `answers[(method, key)]` (a dict or an exception) or a default status."""

    def __init__(self, **answers):
        self.calls = []
        self.answers = answers

    def _answer(self, name, key, default):
        self.calls.append((name, key))
        answer = self.answers.get(f"{name}_{key}", self.answers.get(name, default))
        if isinstance(answer, BaseException):
            raise answer
        return answer

    @staticmethod
    def status_of(key, state="not_connected", **extra):
        return {"provider": key, "state": state, "connected": state == "connected", "expires_at": "",
                "pending_expires_at": "", "app_version": "x@1", "platform": "extension", **extra}

    def status(self, key):
        return self._answer("status", key, self.status_of(key))

    def connect(self, key):
        return self._answer("connect", key, self.status_of(key, "connected", expires_at="2026-10-23T12:34:56Z"))

    def complete(self, key, state=None, code=None):
        self.calls.append(("complete_args", (state, code)))
        return self._answer("complete", key, self.status_of(key, "connected"))

    def clear(self, key):
        return self._answer("clear", key, self.status_of(key))

    def cancel_pending(self, key, state):
        self.calls.append(("cancel_args", state))
        return self._answer("cancel_pending", key, {**self.status_of(key), "cancelled": True})


def make_app(host, invalidate=None):
    flask_app = Flask("connections-test")
    flask_app.before_request(app.refuse_cross_site)
    flask_app.register_blueprint(connection_api.create_blueprint(host=host, invalidate=invalidate))
    return flask_app.test_client()


def call(client, method, path, *, json_body=None, data=None, content_type=None, headers=None):
    kwargs = {"base_url": f"http://{TAILNET}", "headers": headers or {}}
    if json_body is not None:
        kwargs["json"] = json_body
    elif data is not None:
        kwargs["data"] = data
        kwargs["content_type"] = content_type or "application/json"
    return client.open(path, method=method, **kwargs)


def assert_public(payload):
    text = json.dumps(payload)
    for secret in (SECRET, SID, INSTALL, GRANT, "session_secret", "install_id", "X-Zarz", "Traceback"):
        assert secret not in text


# ---- list ----

def test_list_answers_four_safe_rows_without_connecting():
    host = FakeHost(status_qb=FakeHost.status_of("qb", "connected", expires_at="2026-10-23T12:34:56Z",
                                                 session_secret=SECRET, install_id=INSTALL),
                    status_td=FakeHost.status_of("td", "pending", pending_expires_at="2026-10-22T12:44:56Z",
                                                 auth_url=AUTH))
    response = call(make_app(host), "GET", "/api/connections")
    assert response.status_code == 200 and response.headers["Cache-Control"] == "no-store"
    rows = response.get_json()["connections"]
    assert [r["key"] for r in rows] == ["am", "dz", "qb", "td"]
    assert [r["name"] for r in rows] == ["Amazon Music", "Deezer", "Qobuz", "TIDAL"]
    assert all(r["connection_service"] == "reef-direct-v1" for r in rows)
    assert rows[2] == row_of("qb", "connected", expires_at="2026-10-23T12:34:56Z")
    # TIDAL's own pending sign-in shows as pending with its expiry; its URL never appears in a status row.
    assert rows[3] == row_of("td", "pending", pending_expires_at="2026-10-22T12:44:56Z")
    assert all(set(r) <= {"key", "name", "state", "connected", "expires_at", "pending_expires_at", "error",
                          "connection_service", "authorization", "playback"} for r in rows)
    assert_public(response.get_json())
    assert "zarz" not in response.get_data(as_text=True)  # no auth URL in a status row
    assert host.calls == [("status", k) for k in ("am", "dz", "qb", "td")]


def test_list_keeps_other_rows_when_one_status_fails(caplog):
    host = FakeHost(status_dz=RuntimeError(f"boom {SECRET}"),
                    status_am=FakeHost.status_of("am", "unavailable", error="store_dir"),
                    status_qb=FakeHost.status_of("qb", "weird-new-state"))
    with caplog.at_level(logging.DEBUG):
        rows = call(make_app(host), "GET", "/api/connections").get_json()["connections"]
    assert rows[0] == row_of("am", "unavailable", "store_dir")
    assert rows[1]["state"] == "unavailable" and rows[1]["error"] == "status_failed"
    assert rows[2]["state"] == "unavailable" and rows[3]["state"] == "not_connected"
    assert SECRET not in caplog.text


def test_list_with_the_real_host_touches_no_disk_or_network(tmp_path):
    host, http, _ = make_host(tmp_path)
    rows = call(make_app(host), "GET", "/api/connections").get_json()["connections"]
    assert {r["state"] for r in rows} == {"not_connected"}
    assert http.calls == [] and not host.state_dir.exists()


def test_building_the_blueprint_does_not_build_the_default_host(monkeypatch):
    monkeypatch.setattr(ss, "_default", None)
    connection_api.create_blueprint()
    assert ss._default is None


# ---- connect ----

def test_connect_refuses_even_a_well_formed_gateway_page_from_a_host():
    host = FakeHost(connect=FakeHost.status_of("qb", "pending", pending_expires_at="2026-10-22T12:44:56Z",
                                               auth_url=AUTH))
    response = call(make_app(host), "POST", "/api/connections/qb/connect")
    body = response.get_json()
    assert response.status_code == 502 and response.headers["Cache-Control"] == "no-store"
    assert (body["code"], body["reason"], body["retryable"]) == ("protocol_error", "challenge_refused", False)
    assert "auth_url" not in body and "state" not in body and "zarz" not in response.get_data(as_text=True)
    assert host.calls == [("connect", "qb")]


def test_connect_already_connected_has_no_auth_url():
    response = call(make_app(FakeHost()), "POST", "/api/connections/dz/connect", json_body={})
    assert response.status_code == 200
    assert set(response.get_json()) == {"connection"} and response.get_json()["connection"]["connected"]


def test_the_legacy_host_cannot_be_completed_through_the_routes(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, {"auth_url": "https://api.zarz.moe/v2/verify?state="
                                                           "srv-state-1234"}),
                              FakeResponse(200, session_body()))
    invalidated = []
    client = make_app(host, invalidated.append)
    started = call(client, "POST", "/api/connections/td/connect")
    assert started.status_code == 502 and started.get_json()["reason"] == "challenge_refused"
    assert "zarz" not in started.get_data(as_text=True) and "auth_url" not in started.get_json()
    done = call(client, "POST", "/api/connections/td/complete", json_body={"state": "srv-state-1234",
                                                                            "grant": GRANT})
    assert done.status_code == 400 and done.get_json()["code"] == "bad_request"  # a legacy grant body
    assert GRANT not in done.get_data(as_text=True)
    assert len(http.calls) == 1  # the injected host's bootstrap only: the grant never left
    assert host.status("td")["state"] != "connected" and invalidated == []


@pytest.mark.parametrize("auth_url", [
    None, "", "http://api.zarz.moe/v2/challenge?cb=x", "https://evil.example/v2/c?cb=x",
    "https://api.zarz.moe/challenge?" + AUTH.split("?")[1],  # outside /v2/
    "https://api.zarz.moe:443/v2/challenge?" + AUTH.split("?")[1],
    "https://u@api.zarz.moe/v2/challenge?" + AUTH.split("?")[1],
    AUTH + "#frag", AUTH + "&cb=x",  # a second cb
    AUTH + f"&state={STATE[:-1]}0",  # top-level state disagrees with the callback's
    AUTH.replace("reef%3A%2F%2Fsession-grant", "mornye%3A%2F%2Fsession-grant"),
    AUTH.replace("session-grant%3F", "session-grant%2Fx%3F"),
    AUTH.replace("v2grant", "v1grant"),
    AUTH.replace("cb_version%3Dv2grant%26", ""),
    AUTH.replace("%26state%3D", "%26grant%3Dx%26state%3D"),  # an extra field in the callback
    AUTH.replace(STATE, "short"),
    "https://api.zarz.moe/v2/challenge?id=chal-12345",  # no callback at all
    AUTH,  # even the old protocol's exact well-formed page
])
@pytest.mark.parametrize("state", ["pending", "not_connected", "connected"])
def test_connect_refuses_any_auth_url_in_any_state(auth_url, state):
    invalidated = []
    host = FakeHost(connect=FakeHost.status_of("qb", state, auth_url=auth_url))
    response = call(make_app(host, invalidated.append), "POST", "/api/connections/qb/connect")
    body = response.get_json()
    assert response.status_code == 502 and body["code"] == "protocol_error" and body["reason"] == "challenge_refused"
    assert "auth_url" not in body and "state" not in body and "zarz" not in response.get_data(as_text=True)
    assert invalidated == []


@pytest.mark.parametrize("data", [b'{"x":1}', b"[1]", b"nope", b'{"a":1,"a":2}'])
def test_connect_refuses_a_body_other_than_empty_or_empty_object(data):
    host = FakeHost()
    response = call(make_app(host), "POST", "/api/connections/qb/connect", data=data)
    assert response.status_code == 400 and response.get_json()["code"] == "bad_request"
    assert host.calls == []


# ---- complete ----

@pytest.mark.parametrize("key", ["am", "dz", "qb", "td"])
def test_complete_refuses_every_legacy_grant_without_calling_the_host(key):
    host, invalidated = FakeHost(), []
    for state in (STATE, STATE43):
        response = call(make_app(host, invalidated.append), "POST", f"/api/connections/{key}/complete",
                        json_body={"state": state, "grant": GRANT})
        assert response.status_code == 400 and response.get_json()["code"] == "bad_request"
        assert GRANT not in response.get_data(as_text=True)
    assert host.calls == [] and invalidated == []


@pytest.mark.parametrize("key", ["am", "dz", "qb"])
def test_complete_for_the_other_three_is_their_fixed_setup_never_the_host(key):
    host, invalidated = FakeHost(), []
    response = call(make_app(host, invalidated.append), "POST", f"/api/connections/{key}/complete",
                    json_body={"state": STATE43, "code": CODE})
    body = response.get_json()
    assert response.status_code == 409 and response.headers["Cache-Control"] == "no-store"
    assert (body["code"], body["provider"], body["reason"], body["retryable"]) == \
        ("setup_required", key, connection_api.SETUP[key]["reason"], False)
    assert body["error"] == connection_api.SETUP[key]["message"] and body["hint"] == connection_api.SETUP[key]["hint"]
    assert host.calls == [] and invalidated == [] and CODE not in response.get_data(as_text=True)
    assert_public(body)


@pytest.mark.parametrize("data,content_type", [
    (json.dumps({"state": STATE}), None), (json.dumps({"grant": GRANT}), None),
    (json.dumps({"state": STATE, "grant": GRANT, "extra": "x"}), None),
    (json.dumps({"state": STATE, "grant": 5}), None), (json.dumps({"state": ["x"], "grant": GRANT}), None),
    (json.dumps({"state": "short", "grant": GRANT}), None), (json.dumps({"state": STATE, "grant": ""}), None),
    (json.dumps({"state": STATE, "grant": "has space"}), None),
    (json.dumps({"state": STATE, "grant": "x" * 4097}), None),
    (json.dumps({"state": STATE, "grant": "café"}, ensure_ascii=False), None),
    ('{"state":"%s","state":"%s","grant":"g"}' % (STATE, STATE), None),
    (json.dumps({"state": STATE, "grant": GRANT}), "text/plain"),
    ("", None), ("x" * 9000, None), ("[]", None), ('{"state":NaN,"grant":"g"}', None),
])
def test_complete_refuses_malformed_bodies_before_the_host(data, content_type):
    host = FakeHost()
    response = call(make_app(host), "POST", "/api/connections/qb/complete", data=data, content_type=content_type)
    assert response.status_code == 400, data
    body = response.get_json()
    assert body["code"] == "bad_request" and body["provider"] == "qb" and body["retryable"] is False
    assert host.calls == [] and GRANT not in response.get_data(as_text=True)


def test_complete_refuses_a_grant_in_the_url():
    host = FakeHost()
    response = call(make_app(host), "POST", f"/api/connections/qb/complete?grant={GRANT}",
                    json_body={"state": STATE, "grant": GRANT})
    assert response.status_code == 400 and host.calls == []


@pytest.mark.parametrize("error,http,code,reason", [
    (ss.PendingStateError("qb", "callback state does not match", reason="state_mismatch"), 409, "pending_state",
     "state_mismatch"),
    (ss.PendingStateError("qb", "grant was already used", reason="replay"), 409, "pending_state", "replay"),
    (ss.Superseded("qb", "exchange was superseded by clear"), 409, "superseded", ""),
    (ss.NetworkError("qb", "gateway unreachable"), 502, "network_error", ""),
    (ss.DeadlineExceeded("qb", "operation deadline exceeded"), 504, "deadline_exceeded", ""),
    (ss.StoreError("qb", "x", reason="store_dir"), 500, "store_error", "store_dir"),
])
def test_host_errors_are_typed_and_safe(error, http, code, reason):
    host = FakeHost(connect=error)
    response = call(make_app(host), "POST", "/api/connections/qb/connect")
    body = response.get_json()
    assert response.status_code == http and response.headers["Cache-Control"] == "no-store"
    assert set(body) == {"error", "code", "provider", "reason", "status", "retry_after", "retryable", "hint"}
    assert (body["code"], body["provider"], body["reason"]) == (code, "qb", reason)
    assert body["retryable"] is (code in ("network_error", "deadline_exceeded"))


def test_provider_unavailable_and_rate_limit_are_retryable_with_retry_after():
    contract = ss.ErrorContract(code="PROVIDER_UNAVAILABLE", origin="provider", retryable=True,
                                retry_mode="same_operation")
    host = FakeHost(connect=ss.ProviderUnavailable("dz", "provider unavailable", 503, contract, 42))
    response = call(make_app(host), "POST", "/api/connections/dz/connect")
    body = response.get_json()
    assert response.status_code == 503
    assert (body["code"], body["status"], body["retry_after"], body["retryable"]) == \
        ("provider_unavailable", 503, 42, True)
    assert body["reason"] == "provider_unavailable" and "Deezer" in body["hint"]

    host = FakeHost(connect=ss.GatewayError("dz", "rate limited", 429, ss.ErrorContract(code="RATE<script>"), 7))
    response = call(make_app(host), "POST", "/api/connections/dz/connect")
    body = response.get_json()
    assert response.status_code == 429 and body["retry_after"] == 7 and body["retryable"] is True
    assert body["reason"] == "" and "<script>" not in response.get_data(as_text=True)


def test_unexpected_exceptions_never_leak_their_text(caplog):
    host = FakeHost(connect=RuntimeError(f"secret {SECRET} grant {GRANT}"))
    with caplog.at_level(logging.DEBUG):
        response = call(make_app(host), "POST", "/api/connections/qb/connect")
    assert response.status_code == 500 and response.get_json()["code"] == "internal_error"
    assert SECRET not in response.get_data(as_text=True) and GRANT not in response.get_data(as_text=True)
    assert SECRET not in caplog.text and GRANT not in caplog.text


def test_legacy_host_connect_and_callbacks_send_no_grant(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, {"challenge_id": "chal-12345"}),
                              FakeResponse(200, session_body()))
    client = make_app(host)
    started = call(client, "POST", "/api/connections/qb/connect")
    assert started.status_code == 502 and "auth_url" not in started.get_json()
    for key, state in (("qb", "x" * 48), ("dz", STATE), ("qb", STATE), ("qb", STATE43)):
        answer = call(client, "POST", f"/api/connections/{key}/complete", json_body={"state": state, "grant": GRANT})
        assert answer.status_code == 400 and answer.get_json()["code"] == "bad_request"
    assert len(http.calls) == 1 and host.status("qb")["state"] != "connected"


# ---- disconnect / cancel ----

def test_disconnect_clears_then_invalidates_only_that_provider():
    host, invalidated = FakeHost(), []
    response = call(make_app(host, invalidated.append), "DELETE", "/api/connections/td")
    assert response.status_code == 200 and response.headers["Cache-Control"] == "no-store"
    assert response.get_json()["connection"]["state"] == "not_connected"
    assert host.calls == [("clear", "td")] and invalidated == ["td"]


def test_disconnect_reports_a_failed_invalidation_as_retryable():
    def invalidate(key):
        raise RuntimeError(SECRET)

    host = FakeHost()
    response = call(make_app(host, invalidate), "DELETE", "/api/connections/am")
    body = response.get_json()
    assert response.status_code == 500 and body["code"] == "invalidate_failed" and body["retryable"] is True
    assert SECRET not in response.get_data(as_text=True) and host.calls == [("clear", "am")]


def test_disconnect_with_the_real_host_supersedes_an_inflight_signed_request(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, session_body()))
    host.connect("qb")
    client = make_app(host, lambda key: None)

    def disconnect_meanwhile(_call):
        assert call(client, "DELETE", "/api/connections/qb").status_code == 200
        return FakeResponse(200, {"url": "https://cdn.example/a.flac"})

    http.script.append(disconnect_meanwhile)
    with pytest.raises(ss.Superseded):
        host.signed_json("qb", "POST", "/tickets", body={})
    assert host.status("qb")["state"] == "not_connected"


def test_cancel_pending_cancels_nothing_and_never_reaches_the_host():
    host, invalidated = FakeHost(), []
    client = make_app(host, invalidated.append)
    for _ in range(2):  # safe to repeat
        response = call(client, "DELETE", "/api/connections/qb/pending", json_body={"state": STATE43})
        assert response.status_code == 200 and response.headers["Cache-Control"] == "no-store"
        assert response.get_json() == {"connection": row_of("qb", "not_connected"), "cancelled": False}
    assert host.calls == [("status", "qb"), ("status", "qb")] and invalidated == []
    for body in ({}, {"state": "short"}, {"state": STATE}, {"state": STATE43, "grant": GRANT}, {"state": 5},
                 {"state": STATE43 + "="}, {"state": STATE43[:-1] + "+"}):
        assert call(client, "DELETE", "/api/connections/qb/pending", json_body=body).status_code == 400


def test_cancel_pending_leaves_a_legacy_hosts_pending_state_alone(tmp_path):
    host, http, _ = make_host(tmp_path, FakeResponse(200, {"challenge_id": "chal-12345"}))
    host.connect("qb")  # an injected host's own pending verification, made outside the routes
    client = make_app(host)
    answer = call(client, "DELETE", "/api/connections/qb/pending", json_body={"state": STATE43}).get_json()
    assert answer["cancelled"] is False and answer["connection"]["state"] == "unavailable"
    assert answer["connection"]["error"] == "challenge_refused" and "zarz" not in json.dumps(answer)
    assert host.status("qb")["state"] == "pending" and len(http.calls) == 1


# ---- routing and the cross-site guard ----

@pytest.mark.parametrize("method,path", [
    ("POST", "/api/connections/yt/connect"), ("POST", "/api/connections/sc/complete"),
    ("DELETE", "/api/connections/sp"), ("DELETE", "/api/connections/QB/pending"),
    ("POST", "/api/connections/..%2Fqb/connect")])
def test_unknown_providers_are_refused_before_the_host(method, path):
    host = FakeHost()
    response = call(make_app(host), method, path, json_body={"state": STATE, "grant": GRANT})
    assert response.status_code == 404 and host.calls == []
    if response.is_json:
        assert response.get_json()["code"] == "unknown_provider"


@pytest.mark.parametrize("method,path,body", [
    ("POST", "/api/connections/qb/connect", None),
    ("POST", "/api/connections/qb/complete", {"state": STATE43, "code": CODE}),
    ("POST", "/api/connections/td/complete", {"state": STATE43, "code": CODE}),
    ("DELETE", "/api/connections/qb", None),
    ("DELETE", "/api/connections/qb/pending", {"state": STATE43}),
    ("DELETE", "/api/connections/td/pending", {"state": STATE43})])
def test_cross_site_writes_are_refused_by_the_app_guard(method, path, body):
    host = FakeHost()
    client = make_app(host)
    for headers in ({"Sec-Fetch-Site": "cross-site"}, {"Origin": "https://evil.example"}):
        response = call(client, method, path, json_body=body, headers=headers)
        assert response.status_code == 403
    assert host.calls == []
    same = call(client, method, path, json_body=body, headers={"Origin": f"http://{TAILNET}",
                                                                "Sec-Fetch-Site": "same-origin"})
    assert same.status_code == (409 if path == "/api/connections/qb/complete" else 200)


def test_no_generic_proxy_routes():
    client = make_app(FakeHost())
    for method, path in (("GET", "/api/connections/qb"), ("PUT", "/api/connections/qb"),
                         ("GET", "/api/connections/qb/connect"), ("POST", "/api/connections/qb/signed"),
                         ("POST", "/api/connections/qb/connect/extra")):
        assert call(client, method, path).status_code in (404, 405)


# ---- TIDAL's direct sign-in (a recording fake host; the real client is tests/test_tidal_direct_integration.py) ----

def pending_td(url=OFFICIAL, state=STATE43, **extra):
    return {**FakeHost.status_of("td", "pending", pending_expires_at="2026-10-23T12:44:56Z"), "auth_url": url,
            "oauth_state": state, **extra}


def test_tidal_connect_answers_its_official_authorize_url_and_state():
    host, invalidated = FakeHost(connect=pending_td()), []
    response = call(make_app(host, invalidated.append), "POST", "/api/connections/td/connect")
    assert response.status_code == 200 and response.headers["Cache-Control"] == "no-store"
    assert response.get_json() == {"connection": row_of("td", "pending", pending_expires_at="2026-10-23T12:44:56Z"),
                                   "auth_url": OFFICIAL, "state": STATE43}
    assert OFFICIAL == ("https://login.tidal.com/authorize?response_type=code&client_id=reef-client.ID_1~"
                        "&redirect_uri=reef%3A%2F%2Fprovider-oauth%2Ftd&scope=user.read%20playback"
                        f"&code_challenge_method=S256&code_challenge={CHALLENGE}&state={STATE43}")
    assert host.calls == [("connect", "td")] and invalidated == []


_Q = OFFICIAL.split("?", 1)[1]


@pytest.mark.parametrize("url", [
    None, "", 5, OFFICIAL.replace("https://", "http://"),
    "https://login.tidal.com:443/authorize?" + _Q, "https://u@login.tidal.com/authorize?" + _Q,
    "https://u:p@login.tidal.com/authorize?" + _Q, "https://LOGIN.tidal.com/authorize?" + _Q,
    "https://login.tidal.com.evil.example/authorize?" + _Q, "https://evil.example/authorize?" + _Q,
    "https://login.tidal.com/authorize/?" + _Q, "https://login.tidal.com/Authorize?" + _Q,
    "https://login.tidal.com//authorize?" + _Q, "https://login.tidal.com/x/../authorize?" + _Q,
    "https://login.tidal.com\\authorize?" + _Q, "https://login.tidal.com/authorize\\?" + _Q,
    OFFICIAL + "#frag", OFFICIAL + "#", OFFICIAL + "&state=" + STATE43, OFFICIAL + "&prompt=none",
    OFFICIAL + "&", OFFICIAL.replace("response_type=code", "response_type=token"),
    OFFICIAL.replace("response_type=", "response%5Ftype="), OFFICIAL.replace("&scope=", "&sc%6fpe="),
    OFFICIAL.replace("reef%3A%2F%2Fprovider-oauth%2Ftd", "reef%3A%2F%2Fprovider-oauth%2Ftd%2F"),
    OFFICIAL.replace("reef%3A%2F%2Fprovider-oauth%2Ftd", "reef%3A%2F%2Fsession-grant"),
    OFFICIAL.replace("reef%3A%2F%2Fprovider-oauth%2Ftd", "reef://provider-oauth/td"),
    OFFICIAL.replace("reef%3A%2F%2Fprovider-oauth%2Ftd", "https%3A%2F%2Fevil.example%2Fcb"),
    OFFICIAL.replace("user.read%20playback", "user.read%20playback%20r_usr"),
    OFFICIAL.replace("user.read%20playback", "playback%20user.read"),
    OFFICIAL.replace("user.read%20playback", "user.read+playback"),
    OFFICIAL.replace("S256", "plain"), OFFICIAL.replace(CHALLENGE, CHALLENGE[:-1]),
    OFFICIAL.replace(CHALLENGE, CHALLENGE + "A"), OFFICIAL.replace(CHALLENGE, CHALLENGE[:-1] + "="),
    OFFICIAL.replace(CLIENT, "short"), OFFICIAL.replace(CLIENT, "c" * 129), OFFICIAL.replace(CLIENT, "bad%20id1"),
    OFFICIAL.replace("state=" + STATE43, "state=" + STATE43[:-1] + "A"),
    OFFICIAL.replace("&state=" + STATE43, ""), OFFICIAL.replace("client_id=" + CLIENT + "&", ""),
    OFFICIAL.replace("response_type=code&", "") + "&response_type=code",  # reordered
    OFFICIAL.replace("client_id=", "client_id=" + CLIENT + "&client_id="),  # duplicate
    OFFICIAL + " ", " " + OFFICIAL, OFFICIAL.replace("&", "\n&", 1), OFFICIAL + "é",
    OFFICIAL + "&x=" + "a" * 2048, AUTH,
])
def test_tidal_connect_refuses_anything_but_the_exact_official_url(url):
    invalidated = []
    host = FakeHost(connect=pending_td(url))
    response = call(make_app(host, invalidated.append), "POST", "/api/connections/td/connect")
    body = response.get_json()
    assert response.status_code == 502 and body["code"] == "protocol_error" and body["reason"] == "challenge_refused"
    assert "auth_url" not in body and "state" not in body and "connection" not in body
    assert "login.tidal.com" not in response.get_data(as_text=True) and invalidated == []


@pytest.mark.parametrize("answer", [
    pending_td(state=STATE43[:-1] + "A"), pending_td(state=None), pending_td(state="short"),
    {**pending_td(), "state": "not_connected"}, {**pending_td(), "state": "connected"},
    {**pending_td(), "pending_expires_at": ""}, {**pending_td(), "pending_expires_at": "<script>"},
    {k: v for k, v in pending_td().items() if k != "auth_url"},
    {k: v for k, v in pending_td().items() if k != "oauth_state"},
])
def test_tidal_connect_refuses_a_mismatched_or_incomplete_pending_answer(answer):
    response = call(make_app(FakeHost(connect=answer)), "POST", "/api/connections/td/connect")
    assert response.status_code == 502 and response.get_json()["reason"] == "challenge_refused"
    assert "login.tidal.com" not in response.get_data(as_text=True)


@pytest.mark.parametrize("key", ["am", "dz", "qb"])
def test_only_tidal_may_hand_out_a_sign_in_page(key):
    answer = {**pending_td(), "provider": key}
    response = call(make_app(FakeHost(connect=answer)), "POST", f"/api/connections/{key}/connect")
    assert response.status_code == 502 and response.get_json()["reason"] == "challenge_refused"
    assert "login.tidal.com" not in response.get_data(as_text=True)


def test_tidal_complete_passes_exactly_state_and_code_then_invalidates():
    host, invalidated = FakeHost(complete=FakeHost.status_of("td", "connected", expires_at="2026-10-23T13:00:00Z",
                                                             access_token="AT-secret", account="acct")), []
    response = call(make_app(host, invalidated.append), "POST", "/api/connections/td/complete",
                    json_body={"state": STATE43, "code": CODE})
    assert response.status_code == 200 and response.headers["Cache-Control"] == "no-store"
    assert response.get_json() == {"connection": row_of("td", "connected", expires_at="2026-10-23T13:00:00Z")}
    assert host.calls == [("complete_args", (STATE43, CODE)), ("complete", "td")] and invalidated == ["td"]
    text = response.get_data(as_text=True)
    assert "AT-secret" not in text and "acct" not in text and CODE not in text


@pytest.mark.parametrize("body", [
    {"state": STATE43}, {"code": CODE}, {"state": STATE43, "code": CODE, "grant": GRANT},
    {"state": STATE43, "code": ""}, {"state": STATE43, "code": "has space"}, {"state": STATE43, "code": "x" * 2049},
    {"state": STATE43, "code": "tab\there"}, {"state": STATE43, "code": "café"}, {"state": STATE43, "code": 5},
    {"state": STATE, "code": CODE}, {"state": STATE43[:-1], "code": CODE}, {"state": STATE43 + "A", "code": CODE},
    {"state": STATE43[:-1] + "=", "code": CODE}, {"state": STATE43, "code": ["x"]},
])
def test_tidal_complete_refuses_any_other_body_before_the_host(body):
    host, invalidated = FakeHost(), []
    response = call(make_app(host, invalidated.append), "POST", "/api/connections/td/complete",
                    data=json.dumps(body, ensure_ascii=False))
    assert response.status_code == 400 and response.get_json()["code"] == "bad_request"
    assert host.calls == [] and invalidated == []


def test_tidal_complete_refuses_a_code_in_the_url():
    host = FakeHost()
    response = call(make_app(host), "POST", f"/api/connections/td/complete?code={CODE}",
                    json_body={"state": STATE43, "code": CODE})
    assert response.status_code == 400 and host.calls == []


@pytest.mark.parametrize("error,http,code,reason,retryable", [
    (td.SetupRequired("x", reason="setup_required"), 409, "setup_required", "client_id_required", False),
    (td.SetupRequired("x", reason="config_invalid"), 409, "setup_required", "config_invalid", False),
    (td.PendingStateError("x", reason="replay"), 409, "pending_state", "replay", False),
    (td.PendingStateError("x", reason="expired"), 409, "pending_state", "expired", False),
    (td.AuthRefused("x", reason="invalid_grant", status=400), 409, "auth_refused", "invalid_grant", False),
    (td.Superseded("x"), 409, "superseded", "superseded", False),
    (td.Cancelled("x"), 409, "cancelled", "cancelled", True),
    (td.DeadlineExceeded("x"), 504, "deadline_exceeded", "deadline_exceeded", True),
    (td.Unavailable("x", reason="http_5xx", status=503, retry_after=9), 503, "provider_unavailable", "http_5xx", True),
    (td.Unavailable("x", reason="rate_limited", status=429, retry_after=7), 429, "provider_unavailable",
     "rate_limited", True),
    (td.ProtocolError("x", reason="token"), 502, "protocol_error", "token", False),
    (td.RequestRefused("x", reason="redirect"), 502, "request_refused", "redirect", False),
    (td.StoreError("x", reason="store_write"), 500, "store_error", "store_write", False),
])
def test_tidal_direct_errors_are_typed_fixed_text(error, http, code, reason, retryable):
    leaky = type(error)(f"boom {SECRET} https://auth.tidal.com/x", reason=error.reason, status=error.status,
                        retry_after=error.retry_after)
    host, invalidated = FakeHost(complete=leaky), []
    response = call(make_app(host, invalidated.append), "POST", "/api/connections/td/complete",
                    json_body={"state": STATE43, "code": CODE})
    body = response.get_json()
    assert response.status_code == http and response.headers["Cache-Control"] == "no-store"
    assert set(body) == {"error", "code", "provider", "reason", "status", "retry_after", "retryable", "hint"}
    assert (body["code"], body["provider"], body["reason"], body["retryable"]) == (code, "td", reason, retryable)
    text = response.get_data(as_text=True)
    assert SECRET not in text and "boom" not in text and "auth.tidal.com" not in text and "gateway" not in text
    if code == "setup_required":
        setup = connection_api.SETUP_REASONS["td"][reason]
        assert (body["error"], body["hint"]) == (setup["message"], setup["hint"])
        assert "configure_tidal.py" in body["hint"]
    assert invalidated == []


def test_tidal_cancel_passes_the_state_to_the_client_and_reports_it():
    host = FakeHost(cancel_pending={**FakeHost.status_of("td"), "cancelled": True})
    client = make_app(host)
    response = call(client, "DELETE", "/api/connections/td/pending", json_body={"state": STATE43})
    assert response.status_code == 200
    assert response.get_json() == {"connection": row_of("td", "not_connected"), "cancelled": True}
    assert host.calls == [("cancel_args", STATE43), ("cancel_pending", "td")]
    host.answers["cancel_pending"] = {**FakeHost.status_of("td"), "cancelled": "yes"}
    assert call(client, "DELETE", "/api/connections/td/pending",
                json_body={"state": STATE43}).get_json()["cancelled"] is False


@pytest.mark.parametrize("status,shown", [
    ({"state": "unavailable", "error": "setup_required", "setup_reason": "client_id_required"}, "client_id_required"),
    ({"state": "unavailable", "error": "setup_required", "setup_reason": "config_invalid"}, "config_invalid"),
    ({"state": "unavailable", "error": "setup_required", "setup_reason": "api_access_required"}, None),
    ({"state": "unavailable", "error": "setup_required", "setup_reason": "playback_access_required"}, None),
    ({"state": "unavailable", "error": "store_error"}, None),
])
def test_tidal_setup_rows_carry_only_tidals_own_fixed_setup(status, shown):
    row = call(make_app(FakeHost(status_td=status)), "GET", "/api/connections").get_json()["connections"][3]
    assert row["state"] == "unavailable" and row["authorization"] == "none" and row["playback"] == "unverified"
    if shown is None:
        assert "setup" not in row
    else:
        setup = connection_api.SETUP_REASONS["td"][shown]
        assert row["setup"] == {k: setup[k] for k in ("reason", "catalog", "full_audio", "message", "hint")}
        assert row["setup"]["catalog"] is True and row["setup"]["full_audio"] is False


def test_only_a_connected_tidal_row_is_linked():
    host = FakeHost(status_td=FakeHost.status_of("td", "connected", authorization="linked", account="a"),
                    status_am=FakeHost.status_of("am", "connected", authorization="linked"))
    rows = {r["key"]: r for r in call(make_app(host), "GET", "/api/connections").get_json()["connections"]}
    assert rows["td"]["authorization"] == "linked" and rows["td"]["playback"] == "unverified"
    assert rows["am"]["authorization"] == "none" and "playback" not in rows["am"]
    assert "account" not in rows["td"]
