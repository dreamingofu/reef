"""Tidal direct client (sources/tidal_direct.py) against a fake transport: a real requests.Session with a fake adapter
mounted, so redirects, environment, netrc, cookies, headers and bodies go through requests' own machinery. Files live
in private temp directories. Nothing here reaches TIDAL."""
import base64
import collections
import json
import logging
import os
import stat
import threading
from urllib.parse import parse_qsl, urlsplit

import pytest
import requests
from requests.structures import CaseInsensitiveDict

from sources import tidal_direct as td
from sources.tidal_direct import TidalDirect

CLIENT = "reefClient_123"
ACCESS = "acc.ESS-token_1"
REFRESH = "ref.RESH-token_1"
ACCOUNT = "198273645"
CODE = "auth-code_ABC.123"
CDN = "https://sp-ad-fa.audio.tidal.com/mediatracks/CAEaKAgDEiQ"
TRACK = "75413016"


# ---------- fake transport ----------

class Raw:
    """A response body stream; records whether requests closed or released it."""

    def __init__(self, body, gate=None):
        self._body, self._pos, self.closed, self._gate = body, 0, False, gate

    def read(self, n=-1, **_):
        if self._gate is not None:
            self._gate()
            self._gate = None
        if n is None or n < 0:
            n = len(self._body)
        chunk = self._body[self._pos:self._pos + n]
        self._pos += len(chunk)
        return chunk

    def close(self):
        self.closed = True

    release_conn = close


Call = collections.namedtuple("Call", "method url host path query headers body proxies timeout")


class Fake(requests.adapters.BaseAdapter):
    """Answers each request from a per-route queue of (status, body, headers) or callables; an unexpected request
    fails the test."""

    def __init__(self):
        super().__init__()
        self.calls, self.queues, self.raws = [], collections.defaultdict(collections.deque), []

    def on(self, method, path, *answers):
        self.queues[(method, path)].extend(answers)

    def send(self, request, stream=False, timeout=None, verify=True, cert=None, proxies=None):
        parts = urlsplit(request.url)
        body = request.body.decode() if isinstance(request.body, bytes) else request.body
        call = Call(request.method, request.url, parts.hostname, parts.path, dict(parse_qsl(parts.query)),
                    dict(request.headers), body, proxies, timeout)
        self.calls.append(call)
        key = (request.method, parts.path if "trackManifests" not in parts.path else "/v2/trackManifests/*")
        assert self.queues[key], f"unexpected request {key}"
        answer = self.queues[key].popleft()
        if callable(answer):
            answer = answer(call)
        status, payload, headers = (answer + ({},))[:3] if len(answer) == 2 else answer
        gate = None
        if isinstance(payload, tuple):  # (gate, body): gate runs when the body is first read
            gate, payload = payload
        raw = Raw(payload if isinstance(payload, bytes) else json.dumps(payload).encode(), gate)
        self.raws.append(raw)
        response = requests.models.Response()
        response.status_code, response.raw, response.url, response.request = status, raw, request.url, request
        response.headers = CaseInsensitiveDict(headers)
        response.reason = ""
        return response

    def close(self):
        pass


@pytest.fixture
def fake():
    return Fake()


class Clock:
    def __init__(self):
        self.ns = 1_800_000_000 * 1_000_000_000

    def __call__(self):
        return self.ns

    def advance(self, seconds):
        self.ns += int(seconds * 1_000_000_000)


@pytest.fixture
def clock():
    return Clock()


def tokens():
    n = [0]

    def make(size):
        n[0] += 1
        return bytes((n[0] * 7 + i) % 256 for i in range(size))
    return make


def make(path, fake, clock, configure=True):
    if configure:
        td.write_config(path, CLIENT)
    session = requests.Session()
    session.mount("https://", fake)
    session.mount("http://", fake)
    return TidalDirect(path, http=session, clock=clock, token=tokens())


@pytest.fixture
def home(tmp_path):
    return tmp_path / "tidal"


def token_answer(access=ACCESS, refresh=REFRESH, expires=3600, **extra):
    body = {"token_type": "Bearer", "access_token": access, "expires_in": expires, "user_id": 1,
            "user": {"email": "x@example.com"}, "scope": "user.read playback"}
    if refresh is not None:
        body["refresh_token"] = refresh
    body.update(extra)
    return 200, body


def me_answer(account=ACCOUNT):
    return 200, {"data": {"id": account, "type": "users",
                          "attributes": {"username": "owner", "email": "owner@example.com", "country": "US"}},
                 "links": {"self": "/users/me"}}


def connected(home, fake, clock):
    client = make(home, fake, clock)
    start = client.connect()
    fake.on("POST", "/v1/oauth2/token", token_answer())
    fake.on("GET", "/v2/users/me", me_answer())
    client.complete(start["oauth_state"], CODE)
    fake.calls.clear()
    return client


def mpd(seconds=200, rate=44100, extra="", host=CDN):
    return ('<?xml version="1.0" encoding="UTF-8"?><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" '
            f'mediaPresentationDuration="PT{seconds}S"><Period id="0">{extra}'
            '<AdaptationSet id="0" contentType="audio" mimeType="audio/mp4">'
            f'<Representation id="FLAC" codecs="flac" bandwidth="900000" audioSamplingRate="{rate}">'
            f'<SegmentTemplate timescale="{rate}" initialization="{host}/0.mp4?token=x" '
            f'media="{host}/$Number$.mp4?token=x" startNumber="1"><SegmentTimeline>'
            f'<S d="{rate * 10}" r="{seconds // 10 - 1}"/></SegmentTimeline></SegmentTemplate></Representation>'
            '</AdaptationSet></Period></MPD>')


def manifest_doc(text=None, track=TRACK, kind="trackManifests", **attrs):
    text = mpd() if text is None else text
    raw = text if isinstance(text, bytes) else text.encode()
    attributes = {"trackPresentation": "FULL", "formats": ["FLAC"], "hash": "abc",
                  "uri": "data:application/dash+xml;base64," + base64.b64encode(raw).decode()}
    attributes.update(attrs)
    attributes = {k: v for k, v in attributes.items() if v is not DROP}
    return {"data": {"id": track, "type": kind, "attributes": attributes}, "links": {"self": "/x"}}


DROP = object()
MANIFEST = ("GET", "/v2/trackManifests/*")


# ---------- configuration and files ----------

def test_missing_config_is_setup_required_with_no_network_and_no_files(home, fake, clock):
    client = make(home, fake, clock, configure=False)
    status = client.status()
    assert status["state"] == "unavailable" and status["error"] == "setup_required" and not status["connected"]
    assert status["playback"] == "unverified"
    with pytest.raises(td.SetupRequired):
        client.connect()
    with pytest.raises(td.SetupRequired):
        client.complete("A" * 43, CODE)
    with pytest.raises(td.SetupRequired):
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert client.clear()["state"] == "unavailable"
    assert not home.exists() and fake.calls == []


@pytest.mark.parametrize("umask", [0o022, 0o177, 0o077, 0o277])
def test_write_config_is_private_whatever_the_umask(home, umask):
    old = os.umask(umask)
    try:
        td.write_config(home, " " + CLIENT + "\n")
    finally:
        os.umask(old)
    assert stat.S_IMODE(os.stat(home).st_mode) == 0o700
    assert stat.S_IMODE(os.stat(home / "config.json").st_mode) == 0o600
    assert json.loads((home / "config.json").read_text()) == {"version": 1, "client_id": CLIENT}
    assert [p.name for p in home.iterdir()] == ["config.json"]


@pytest.mark.parametrize("bad", ["", "short", "has space in it", "x" * 129, None, 12345678, "évilclient"])
def test_write_config_refuses_bad_client_ids(home, bad):
    with pytest.raises(td.SetupRequired):
        td.write_config(home, bad)
    assert not home.exists()


def test_configure_from_stream_reads_one_line(home):
    import io
    td.configure_from_stream(home, io.StringIO(CLIENT + "\nignored\n"))
    assert json.loads((home / "config.json").read_text())["client_id"] == CLIENT


def test_write_config_refuses_an_unsafe_directory(home):
    home.mkdir(mode=0o755)
    os.chmod(home, 0o755)
    with pytest.raises(td.StoreError) as e:
        td.write_config(home, CLIENT)
    assert e.value.reason == "store_dir" and not (home / "config.json").exists()


def _config_cases():
    def raw(text):
        return lambda home: (home / "config.json").write_text(text)

    def mode(m):
        return lambda home: os.chmod(home / "config.json", m)

    def symlink(home):
        target = home.parent / "elsewhere.json"
        target.write_text(json.dumps({"version": 1, "client_id": CLIENT}))
        os.chmod(target, 0o600)
        (home / "config.json").unlink()
        os.symlink(target, home / "config.json")

    def fifo(home):
        (home / "config.json").unlink()
        os.mkfifo(home / "config.json", 0o600)

    def hardlink(home):
        os.link(home / "config.json", home.parent / "second-link.json")

    def dir_mode(home):
        os.chmod(home, 0o750)

    return [(raw("{not json"), "config_invalid"), (raw('{"version": 1, "client_id": "short"}'), "config_invalid"),
            (raw('{"version": 1, "client_id": "%s", "secret": "x"}' % CLIENT), "config_invalid"),
            (raw('{"version": 1, "client_id": "%s", "client_id": "%s"}' % (CLIENT, CLIENT)), "config_invalid"),
            (raw('{"version": 2, "client_id": "%s"}' % CLIENT), "config_invalid"),
            (mode(0o644), "store_file"), (mode(0o640), "store_file"), (symlink, "store_file"),
            (fifo, "store_file"), (hardlink, "store_file"), (dir_mode, "store_dir")]


@pytest.mark.parametrize("mutate, error", _config_cases())
def test_unsafe_or_invalid_config_is_unavailable_without_network(home, fake, clock, mutate, error):
    td.write_config(home, CLIENT)
    mutate(home)
    client = make(home, fake, clock, configure=False)
    status = client.status()
    assert status == {**status, "state": "unavailable", "error": error, "connected": False}
    with pytest.raises(td.SetupRequired) as e:
        client.connect()
    assert e.value.reason == error and fake.calls == []


def test_directory_symlink_is_refused(tmp_path, fake, clock):
    real = tmp_path / "real"
    td.write_config(real, CLIENT)
    os.symlink(real, tmp_path / "link")
    client = make(tmp_path / "link", fake, clock, configure=False)
    assert client.status()["error"] == "store_dir"


def test_configuration_is_read_once_per_process(home, fake, clock):
    client = make(home, fake, clock, configure=False)
    assert client.status()["error"] == "setup_required"
    td.write_config(home, CLIENT)
    assert client.status()["error"] == "setup_required"   # restart needed
    assert make(home, fake, clock, configure=False).status()["state"] == "not_connected"


@pytest.mark.parametrize("mutate", [
    lambda p: os.chmod(p, 0o644),
    lambda p: os.link(p, p.parent.parent / "other"),
    lambda p: (p.unlink(), os.mkfifo(p, 0o600)),
    lambda p: (p.write_text("{}"), os.chmod(p, 0o600)),
    lambda p: (p.write_text('{"version": 1}'), os.chmod(p, 0o600)),
])
def test_unsafe_or_malformed_token_file_is_unavailable(home, fake, clock, mutate):
    connected(home, fake, clock)
    mutate(home / "token.json")
    client = make(home, fake, clock, configure=False)
    status = client.status()
    assert status["state"] == "unavailable" and status["error"] in ("store_file", "store_record")
    with pytest.raises(td.StoreError):
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert fake.calls == []


def test_token_record_for_another_client_id_is_not_used(home, fake, clock):
    connected(home, fake, clock)
    td.write_config(home, "anotherClient")
    client = make(home, fake, clock, configure=False)
    assert client.status()["state"] == "not_connected"
    with pytest.raises(td.ConnectionRequired):
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert fake.calls == []


# ---------- connect: PKCE and the authorize URL ----------

def test_rfc7636_appendix_b_vector():
    verifier = td._b64url(bytes([116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186, 22,
                                 212, 37, 77, 105, 214, 191, 240, 91, 88, 5, 88, 83, 132, 141, 121]))
    assert verifier == "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    assert td.code_challenge(verifier) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"


def test_connect_builds_the_exact_authorize_url_without_network(home, fake, clock):
    client = make(home, fake, clock)
    start = client.connect()
    url = urlsplit(start["auth_url"])
    assert (url.scheme, url.netloc, url.path) == ("https", "login.tidal.com", "/authorize")
    query = parse_qsl(url.query, keep_blank_values=True)
    assert [k for k, _ in query] == ["response_type", "client_id", "redirect_uri", "scope",
                                     "code_challenge_method", "code_challenge", "state"]
    q = dict(query)
    verifier = client._pending.verifier
    assert q == {"response_type": "code", "client_id": CLIENT, "redirect_uri": "reef://provider-oauth/td",
                 "scope": "user.read playback", "code_challenge_method": "S256",
                 "code_challenge": td.code_challenge(verifier), "state": start["oauth_state"]}
    assert "scope=user.read%20playback" in url.query and "redirect_uri=reef%3A%2F%2Fprovider-oauth%2Ftd" in url.query
    assert len(start["oauth_state"]) == 43 and len(base64.urlsafe_b64decode(start["oauth_state"] + "=")) == 32
    assert 43 <= len(verifier) <= 128 and verifier not in json.dumps(start) and verifier != start["oauth_state"]
    assert start["state"] == "pending" and start["pending_expires_at"].endswith("Z")
    assert {k: start[k] for k in ("provider", "connected", "authorization", "playback")} == \
        {"provider": "td", "connected": False, "authorization": "none", "playback": "unverified"}
    assert client.status()["state"] == "pending" and fake.calls == []
    assert [p.name for p in home.iterdir()] == ["config.json"]


def test_connect_reuses_the_live_pending_then_makes_a_new_one(home, fake, clock):
    client = make(home, fake, clock)
    first = client.connect()
    assert client.connect() == first
    clock.advance(td.PENDING_TTL_S)
    assert client.status()["state"] == "not_connected"
    second = client.connect()
    assert second["oauth_state"] != first["oauth_state"] and second["auth_url"] != first["auth_url"]


def test_connect_when_connected_returns_status_only(home, fake, clock):
    client = connected(home, fake, clock)
    status = client.connect()
    assert status["state"] == "connected" and "auth_url" not in status


# ---------- complete: callback checks happen before any network ----------

def test_bad_callbacks_never_reach_the_network(home, fake, clock):
    client = make(home, fake, clock)
    with pytest.raises(td.PendingStateError) as e:
        client.complete("A" * 43, CODE)
    assert e.value.reason == "no_pending"
    start = client.connect()
    for state, code, reason in [("A" * 43, CODE, "state_mismatch"), ("short", CODE, "malformed"),
                                (start["oauth_state"], "", "malformed"), (start["oauth_state"], "a b", "malformed"),
                                (start["oauth_state"], None, "malformed"), (None, CODE, "malformed"),
                                (start["oauth_state"] + "\n", CODE, "malformed")]:
        with pytest.raises(td.PendingStateError) as e:
            client.complete(state, code)
        assert e.value.reason == reason and e.value.provider == "td"
    assert client.status()["state"] == "pending"   # a wrong state doesn't burn the real one
    assert client.cancel_pending("A" * 43)["cancelled"] is False
    assert client.cancel_pending(start["oauth_state"])["cancelled"] is True
    with pytest.raises(td.PendingStateError) as e:
        client.complete(start["oauth_state"], CODE)
    assert e.value.reason == "replay" or e.value.reason == "no_pending"
    again = client.connect()
    clock.advance(td.PENDING_TTL_S + 1)
    with pytest.raises(td.PendingStateError) as e:
        client.complete(again["oauth_state"], CODE)
    assert e.value.reason == "expired"
    with pytest.raises(td.PendingStateError) as e:
        client.complete(again["oauth_state"], CODE)
    assert e.value.reason == "replay"
    third = client.connect()
    client.clear()
    with pytest.raises(td.PendingStateError) as e:
        client.complete(third["oauth_state"], CODE)
    assert e.value.reason == "no_pending"
    assert fake.calls == [] and not (home / "token.json").exists()


def test_complete_exchanges_exactly_once_validates_the_account_and_saves_privately(home, fake, clock, caplog,
                                                                                    monkeypatch):
    netrc = home.parent / "netrc"
    netrc.write_text("machine auth.tidal.com login a password b\nmachine openapi.tidal.com login a password b\n")
    os.chmod(netrc, 0o600)
    monkeypatch.setenv("NETRC", str(netrc))
    monkeypatch.setenv("HOME", str(home.parent))
    for name in ("HTTPS_PROXY", "https_proxy", "ALL_PROXY"):
        monkeypatch.setenv(name, "http://proxy.invalid:3128")
    caplog.set_level(logging.DEBUG)
    client = make(home, fake, clock)
    start = client.connect()
    verifier = client._pending.verifier
    fake.on("POST", "/v1/oauth2/token", token_answer())
    fake.on("GET", "/v2/users/me", me_answer())
    status = client.complete(start["oauth_state"], CODE)
    assert status["state"] == "connected" and status["connected"] is True
    assert status["authorization"] == "linked" and status["playback"] == "unverified"
    token, me = fake.calls
    assert (token.method, token.url) == ("POST", "https://auth.tidal.com/v1/oauth2/token")
    assert dict(parse_qsl(token.body)) == {"grant_type": "authorization_code", "client_id": CLIENT, "code": CODE,
                                           "redirect_uri": "reef://provider-oauth/td", "code_verifier": verifier}
    assert token.headers["Content-Type"] == "application/x-www-form-urlencoded"
    for call in (token, me):
        assert "Cookie" not in call.headers and not call.proxies
        assert set(call.headers) <= {"Accept", "Accept-Encoding", "User-Agent", "Content-Type", "Content-Length",
                                     "Authorization"}
    assert "Authorization" not in token.headers
    assert (me.method, me.url, me.headers["Authorization"]) == \
        ("GET", "https://openapi.tidal.com/v2/users/me", f"Bearer {ACCESS}")
    assert all(raw.closed for raw in fake.raws)
    record = json.loads((home / "token.json").read_text())
    assert stat.S_IMODE(os.stat(home / "token.json").st_mode) == 0o600
    assert record["access_token"] == ACCESS and record["refresh_token"] == REFRESH and ACCOUNT not in json.dumps(record)
    assert "email" not in json.dumps(record)
    shown = json.dumps(status) + caplog.text
    for secret in (ACCESS, REFRESH, CODE, verifier, ACCOUNT, "example.com", start["oauth_state"]):
        assert secret not in shown
    with pytest.raises(td.PendingStateError) as e:
        client.complete(start["oauth_state"], CODE)
    assert e.value.reason == "replay" and len(fake.calls) == 2
    assert make(home, fake, clock, configure=False).status()["state"] == "connected"


@pytest.mark.parametrize("answer, reason", [
    ((200, b"not json"), "token"),
    ((200, b'{"token_type": "Bearer", "token_type": "Bearer", "access_token": "a", "expires_in": 5, '
           b'"refresh_token": "r"}'), "token"),
    ((200, b'[1]'), "token"),
    ((200, b'\xef\xbb\xbf{}'), "token"),
    (token_answer(token_type="MAC"), "token_type"),
    (token_answer(token_type=None), "token_type"),
    (token_answer(access=""), "token"),
    (token_answer(access="has space"), "token"),
    (token_answer(access="x" * 8193), "token"),
    (token_answer(access=123), "token"),
    (token_answer(expires=True), "token_expiry"),
    (token_answer(expires=3600.0), "token_expiry"),
    (token_answer(expires=0), "token_expiry"),
    (token_answer(expires=-5), "token_expiry"),
    (token_answer(expires=10 ** 30), "token_expiry"),
    (token_answer(expires="3600"), "token_expiry"),
    ((200, b'{"token_type": "Bearer", "access_token": "a", "expires_in": NaN, "refresh_token": "r"}'), "token"),
    (token_answer(refresh=None), "refresh_token"),
    (token_answer(refresh=""), "refresh_token"),
    (token_answer(refresh="new\nline"), "refresh_token"),
    (token_answer(scope="user.read"), "scope"),
    (token_answer(scope="playback r_usr"), "scope"),
    (token_answer(scope=["user.read", "playback"]), "scope"),
    (token_answer(scope="user.read  playback"), "scope"),
])
def test_bad_token_answers_are_refused_and_nothing_is_saved(home, fake, clock, answer, reason):
    client = make(home, fake, clock)
    start = client.connect()
    fake.on("POST", "/v1/oauth2/token", answer)
    with pytest.raises(td.ProtocolError) as e:
        client.complete(start["oauth_state"], CODE)
    assert e.value.reason == reason and len(fake.calls) == 1   # no account check, no retry
    assert not (home / "token.json").exists() and client.status()["state"] == "not_connected"


def test_token_answer_variants_that_are_fine(home, fake, clock):
    for n, variant in enumerate((token_answer(token_type="bearer"), token_answer(token_type="BEARER"),
                                 token_answer(scope="playback user.read collection.read"))):
        client = make(home.parent / f"variant{n}", fake, clock)
        start = client.connect()
        fake.on("POST", "/v1/oauth2/token", variant)
        fake.on("GET", "/v2/users/me", me_answer())
        assert client.complete(start["oauth_state"], CODE)["state"] == "connected"
        client.clear()


def test_missing_scope_means_the_requested_scopes(home, fake, clock):
    client = make(home, fake, clock)
    start = client.connect()
    status, body = token_answer()
    del body["scope"]
    fake.on("POST", "/v1/oauth2/token", (status, body))
    fake.on("GET", "/v2/users/me", me_answer())
    assert client.complete(start["oauth_state"], CODE)["state"] == "connected"


@pytest.mark.parametrize("answer, error, reason", [
    (me_answer(account=""), td.ProtocolError, "account"),
    (me_answer(account="a/b"), td.ProtocolError, "account"),
    ((200, {"data": {"id": ACCOUNT, "type": "artists"}}), td.ProtocolError, "account"),
    ((200, {"data": [{"id": ACCOUNT, "type": "users"}]}), td.ProtocolError, "account"),
    ((200, {"data": {"id": 198273645, "type": "users"}}), td.ProtocolError, "account"),
    ((401, {"errors": [{"code": "UNAUTHORIZED", "status": "401"}]}), td.AuthRefused, "account"),
    ((403, {}), td.AuthRefused, "account"),
    ((503, {}, {"Retry-After": "7"}), td.Unavailable, "http_503"),
])
def test_account_must_validate_before_anything_is_saved(home, fake, clock, answer, error, reason):
    client = make(home, fake, clock)
    start = client.connect()
    fake.on("POST", "/v1/oauth2/token", token_answer())
    fake.on("GET", "/v2/users/me", answer)
    with pytest.raises(error) as e:
        client.complete(start["oauth_state"], CODE)
    assert e.value.reason == reason and not (home / "token.json").exists()
    assert len(fake.calls) == 2


@pytest.mark.parametrize("answer, error, reason, retryable", [
    ((400, {"error": "invalid_grant", "error_description": "secret detail"}), td.AuthRefused, "invalid_grant",
     False),
    ((400, {"error": "something_else"}), td.ProtocolError, "http_400", False),
    ((429, {}, {"Retry-After": "30"}), td.Unavailable, "rate_limited", True),
    ((502, b"<html>gateway</html>"), td.Unavailable, "http_502", True),
    ((302, b"", {"Location": "https://auth.tidal.com/v1/oauth2/token"}), td.RequestRefused, "redirect", False),
    ((307, b"", {"Location": "https://evil.example/steal"}), td.RequestRefused, "redirect", False),
    ((200, b"x" * (64 * 1024 + 1)), td.RequestRefused, "size", False),
    ((200, b"{}", {"Content-Length": str(10 ** 9)}), td.RequestRefused, "size", False),
])
def test_code_exchange_failures_are_typed_and_never_retried(home, fake, clock, caplog, answer, error, reason,
                                                            retryable):
    client = make(home, fake, clock)
    start = client.connect()
    fake.on("POST", "/v1/oauth2/token", answer)
    with pytest.raises(error) as e:
        client.complete(start["oauth_state"], CODE)
    assert e.value.reason == reason and e.value.retryable is retryable and len(fake.calls) == 1
    assert "secret detail" not in str(e.value) + caplog.text and "evil" not in caplog.text
    assert all(raw.closed for raw in fake.raws)
    if reason == "rate_limited":
        assert e.value.retry_after == 30 and e.value.status == 429
    if reason == "redirect":
        assert fake.raws[-1]._pos == 0 and e.value.status in (302, 307)   # closed unread, never followed
    assert not (home / "token.json").exists()


def test_network_failure_is_typed(home, fake, clock):
    client = make(home, fake, clock)
    start = client.connect()

    def boom(call):
        raise requests.ConnectionError("connect to auth.tidal.com with secret")
    fake.on("POST", "/v1/oauth2/token", boom)
    with pytest.raises(td.Unavailable) as e:
        client.complete(start["oauth_state"], CODE)
    assert e.value.reason == "network" and "secret" not in str(e.value)


def test_the_default_session_ignores_the_environment(home):
    td.write_config(home, CLIENT)
    session = TidalDirect(home)._client()
    assert session.trust_env is False and session.max_redirects == 0 and not session.proxies
    assert session.auth is None and dict(session.headers) == {}


# ---------- refresh ----------

def test_refresh_omission_keeps_the_old_refresh_token(home, fake, clock):
    client = connected(home, fake, clock)
    clock.advance(3600)
    fake.on("POST", "/v1/oauth2/token", token_answer(access="acc2", refresh=None))
    fake.on(*MANIFEST, (200, manifest_doc()))
    info = client.manifest(TRACK, "LOSSLESS", expected_s=200)
    refresh, manifest = fake.calls
    assert dict(parse_qsl(refresh.body)) == {"grant_type": "refresh_token", "refresh_token": REFRESH,
                                             "client_id": CLIENT, "scope": "user.read playback"}
    assert "Authorization" not in refresh.headers and manifest.headers["Authorization"] == "Bearer acc2"
    record = json.loads((home / "token.json").read_text())
    assert (record["access_token"], record["refresh_token"]) == ("acc2", REFRESH)
    assert client.is_current(info["auth_generation"])


def test_refresh_rotation_replaces_the_refresh_token(home, fake, clock):
    client = connected(home, fake, clock)
    generation = client._generation
    clock.advance(3600)
    fake.on("POST", "/v1/oauth2/token", token_answer(access="acc2", refresh="ref2"))
    fake.on(*MANIFEST, (200, manifest_doc()))
    info = client.manifest(TRACK, "LOSSLESS", expected_s=200)
    record = json.loads((home / "token.json").read_text())
    assert (record["access_token"], record["refresh_token"]) == ("acc2", "ref2")
    assert info["auth_generation"] == generation   # same account and session: no fabricated new session


@pytest.mark.parametrize("bad", ["", "with space", 5, None, "x" * 8193])
def test_invalid_rotated_refresh_token_rejects_the_whole_answer(home, fake, clock, bad):
    client = connected(home, fake, clock)
    before = (home / "token.json").read_bytes()
    clock.advance(3600)
    fake.on("POST", "/v1/oauth2/token", token_answer(access="acc2", refresh=REFRESH, refresh_token=bad))
    with pytest.raises(td.ProtocolError) as e:
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert e.value.reason == "refresh_token" and len(fake.calls) == 1
    assert (home / "token.json").read_bytes() == before and client.status()["state"] == "connected"


@pytest.mark.parametrize("answer, error", [((503, {}), td.Unavailable), ((400, {"error": "invalid_request"}),
                                                                       td.AuthRefused)])
def test_transient_refresh_failure_keeps_the_session(home, fake, clock, answer, error):
    client = connected(home, fake, clock)
    before = (home / "token.json").read_bytes()
    clock.advance(3600)
    fake.on("POST", "/v1/oauth2/token", answer)
    with pytest.raises(error):
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert (home / "token.json").read_bytes() == before and client.status()["state"] == "connected"


def _assert_tombstoned(home, fake, clock, client, generation):
    assert client.status()["state"] == "expired" and not client.is_current(generation)
    record = json.loads((home / "token.json").read_text())
    assert record["dead"] is True and not {"access_token", "refresh_token", "account"} & set(record)
    assert stat.S_IMODE(os.stat(home / "token.json").st_mode) == 0o600
    calls = len(fake.calls)
    reloaded = make(home, fake, clock, configure=False)
    assert reloaded.status()["state"] == "expired"
    with pytest.raises(td.ConnectionRequired) as e:
        reloaded.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert e.value.reason == "expired" and len(fake.calls) == calls
    assert reloaded.connect()["state"] == "pending" and reloaded.status()["state"] == "pending"
    assert reloaded.clear()["state"] == "not_connected" and not (home / "token.json").exists()


@pytest.mark.parametrize("error", ["invalid_grant", "invalid_client", "unauthorized_client"])
def test_terminal_refresh_refusal_tombstones_durably(home, fake, clock, error):
    client = connected(home, fake, clock)
    generation = client._generation
    clock.advance(3600)
    fake.on("POST", "/v1/oauth2/token", (400, {"error": error}))
    with pytest.raises(td.ConnectionRequired) as e:
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert e.value.reason == "expired" and len(fake.calls) == 1
    _assert_tombstoned(home, fake, clock, client, generation)


def test_401_refreshes_once_and_retries_once_then_tombstones(home, fake, clock):
    client = connected(home, fake, clock)
    generation = client._generation
    unauthorized = (401, {"errors": [{"code": "UNAUTHORIZED", "status": "401"}]})
    fake.on(*MANIFEST, unauthorized, unauthorized)
    fake.on("POST", "/v1/oauth2/token", token_answer(access="acc2"))
    with pytest.raises(td.ConnectionRequired) as e:
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert e.value.reason == "expired"
    assert [(c.method, c.host) for c in fake.calls] == [("GET", "openapi.tidal.com"), ("POST", "auth.tidal.com"),
                                                        ("GET", "openapi.tidal.com")]
    assert fake.calls[0].headers["Authorization"] == f"Bearer {ACCESS}"
    assert fake.calls[2].headers["Authorization"] == "Bearer acc2"
    _assert_tombstoned(home, fake, clock, client, generation)


def test_401_then_success_after_one_refresh(home, fake, clock):
    client = connected(home, fake, clock)
    fake.on(*MANIFEST, (401, {}), (200, manifest_doc()))
    fake.on("POST", "/v1/oauth2/token", token_answer(access="acc2"))
    assert client.manifest(TRACK, "LOSSLESS", expected_s=200)["kind"] == "dash"
    assert client.status()["state"] == "connected" and len(fake.calls) == 3


def test_expiry_refresh_uses_the_one_refresh_so_a_401_after_it_tombstones(home, fake, clock):
    client = connected(home, fake, clock)
    generation = client._generation
    clock.advance(3600)
    fake.on("POST", "/v1/oauth2/token", token_answer(access="acc2"), token_answer(access="acc3"))
    fake.on(*MANIFEST, (401, {}), (200, manifest_doc()))
    with pytest.raises(td.ConnectionRequired) as e:
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert e.value.reason == "expired"
    assert [(c.method, c.host) for c in fake.calls] == [("POST", "auth.tidal.com"), ("GET", "openapi.tidal.com")]
    assert fake.calls[1].headers["Authorization"] == "Bearer acc2"
    _assert_tombstoned(home, fake, clock, client, generation)


def test_concurrent_refreshes_share_one_flight(home, fake, clock):
    client = connected(home, fake, clock)
    clock.advance(3600)
    release, entered = threading.Event(), threading.Event()

    def slow(call):
        entered.set()
        assert release.wait(5)
        return token_answer(access="acc2")
    fake.on("POST", "/v1/oauth2/token", slow)
    fake.on(*MANIFEST, (200, manifest_doc()), (200, manifest_doc()))
    results = []
    threads = [threading.Thread(target=lambda: results.append(client.manifest(TRACK, "LOSSLESS", expected_s=200)))
               for _ in range(2)]
    threads[0].start()
    assert entered.wait(5)
    threads[1].start()
    release.set()
    for t in threads:
        t.join(5)
    assert len(results) == 2
    assert [c.host for c in fake.calls].count("auth.tidal.com") == 1
    assert all(c.headers["Authorization"] == "Bearer acc2" for c in fake.calls if c.host == "openapi.tidal.com")


# ---------- fences: nothing late lands ----------

def _blocked(answer):
    """An answer whose body read waits until released; `entered` is set when the request is in flight."""
    entered, release = threading.Event(), threading.Event()

    def respond(call):
        status, body = answer[:2]

        def gate():
            entered.set()
            assert release.wait(5)
        return status, (gate, json.dumps(body).encode())
    return respond, entered, release


def _run(target):
    box = {}

    def run():
        try:
            box["result"] = target()
        except Exception as e:  # noqa: BLE001 - the test inspects it
            box["error"] = e
    thread = threading.Thread(target=run)
    thread.start()
    return thread, box


@pytest.mark.parametrize("interrupt", ["clear", "connect"])
def test_late_code_exchange_never_saves(home, fake, clock, interrupt):
    client = make(home, fake, clock)
    start = client.connect()
    respond, entered, release = _blocked(token_answer())
    fake.on("POST", "/v1/oauth2/token", respond)
    thread, box = _run(lambda: client.complete(start["oauth_state"], CODE))
    assert entered.wait(5)
    status = client.clear() if interrupt == "clear" else client.connect()   # not blocked by the exchange
    assert status["state"] in ("not_connected", "pending")
    release.set()
    thread.join(5)
    assert isinstance(box.get("error"), td.Superseded)
    assert len(fake.calls) == 1 and not (home / "token.json").exists()
    assert client.status()["state"] == ("not_connected" if interrupt == "clear" else "pending")


def test_late_account_check_never_saves(home, fake, clock):
    client = make(home, fake, clock)
    start = client.connect()
    fake.on("POST", "/v1/oauth2/token", token_answer())
    respond, entered, release = _blocked(me_answer())
    fake.on("GET", "/v2/users/me", respond)
    thread, box = _run(lambda: client.complete(start["oauth_state"], CODE))
    assert entered.wait(5)
    client.clear()
    release.set()
    thread.join(5)
    assert isinstance(box.get("error"), td.Superseded) and not (home / "token.json").exists()


def test_cancel_with_a_corrupt_token_file_is_typed(home, fake, clock):
    client = make(home, fake, clock)
    (home / "token.json").write_bytes(b"{broken")
    os.chmod(home / "token.json", 0o600)
    result = client.cancel_pending("A" * 43)
    assert result["state"] == "unavailable" and result["error"] == "store_record" and result["cancelled"] is False
    assert fake.calls == [] and (home / "token.json").read_bytes() == b"{broken"


@pytest.mark.parametrize("stage", ["token", "account"])
def test_matching_cancel_fences_the_completion_in_flight(home, fake, clock, stage):
    client = make(home, fake, clock)
    start = client.connect()
    respond, entered, release = _blocked(token_answer() if stage == "token" else me_answer())
    fake.on("POST", "/v1/oauth2/token", respond if stage == "token" else token_answer())
    if stage == "account":
        fake.on("GET", "/v2/users/me", respond)
    thread, box = _run(lambda: client.complete(start["oauth_state"], CODE))
    assert entered.wait(5)
    try:
        assert client.cancel_pending("A" * 43)["cancelled"] is False   # a wrong state fences nothing
        result = client.cancel_pending(start["oauth_state"])
        assert result["cancelled"] is True and result["state"] == "not_connected"
        assert client.cancel_pending(start["oauth_state"])["cancelled"] is False  # only once
    finally:
        release.set()
        thread.join(5)
    assert isinstance(box.get("error"), td.Superseded)
    assert len(fake.calls) == (1 if stage == "token" else 2)   # no account check after a cancelled exchange
    assert not (home / "token.json").exists() and client.status()["state"] == "not_connected"
    with pytest.raises(td.PendingStateError) as e:
        client.complete(start["oauth_state"], CODE)
    assert e.value.reason == "replay"


def test_cancel_after_a_completion_landed_keeps_the_session(home, fake, clock):
    client = make(home, fake, clock)
    start = client.connect()
    fake.on("POST", "/v1/oauth2/token", token_answer())
    fake.on("GET", "/v2/users/me", me_answer())
    client.complete(start["oauth_state"], CODE)
    generation = client._generation
    result = client.cancel_pending(start["oauth_state"])
    assert result["cancelled"] is False and result["state"] == "connected"
    assert client.is_current(generation) and (home / "token.json").exists()


def test_a_stale_completion_never_touches_a_newer_one(home, fake, clock):
    client = make(home, fake, clock)
    old = client.connect()
    old_respond, old_entered, old_release = _blocked(token_answer(access="old"))
    new_respond, new_entered, new_release = _blocked(token_answer(access="new"))
    fake.on("POST", "/v1/oauth2/token", old_respond, new_respond)
    fake.on("GET", "/v2/users/me", me_answer())
    old_thread, old_box = _run(lambda: client.complete(old["oauth_state"], CODE))
    assert old_entered.wait(5)
    new = client.connect()   # a new pending supersedes the exchange in flight
    assert new["oauth_state"] != old["oauth_state"]
    new_thread, new_box = _run(lambda: client.complete(new["oauth_state"], CODE))
    try:
        assert new_entered.wait(5)
        assert client.cancel_pending(old["oauth_state"])["cancelled"] is False   # stale: no effect on the new one
        old_release.set()
        old_thread.join(5)
        assert isinstance(old_box.get("error"), td.Superseded)
        assert client._completing is not None and client._completing.state == new["oauth_state"]
    finally:
        old_release.set()
        new_release.set()
        old_thread.join(5)
        new_thread.join(5)
    assert new_box["result"]["state"] == "connected" and client._completing is None
    assert json.loads((home / "token.json").read_text())["access_token"] == "new"


@pytest.mark.parametrize("answer", [token_answer(access="acc2"), (400, {"error": "invalid_grant"})])
def test_late_refresh_never_resurrects_after_clear(home, fake, clock, answer):
    client = connected(home, fake, clock)
    clock.advance(3600)
    respond, entered, release = _blocked(answer)
    fake.on("POST", "/v1/oauth2/token", respond)
    thread, box = _run(lambda: client.manifest(TRACK, "LOSSLESS", expected_s=200))
    assert entered.wait(5)
    assert client.clear()["state"] == "not_connected"
    release.set()
    thread.join(5)
    assert isinstance(box.get("error"), td.Superseded)
    assert not (home / "token.json").exists() and client.status()["state"] == "not_connected"
    assert make(home, fake, clock, configure=False).status()["state"] == "not_connected"


def test_late_refresh_never_overwrites_a_newer_session(home, fake, clock):
    client = connected(home, fake, clock)
    clock.advance(3600)
    respond, entered, release = _blocked(token_answer(access="stale"))
    fake.on("POST", "/v1/oauth2/token", respond)
    thread, box = _run(lambda: client.manifest(TRACK, "LOSSLESS", expected_s=200))
    assert entered.wait(5)
    client.clear()
    start = client.connect()
    fake.on("POST", "/v1/oauth2/token", token_answer(access="fresh", refresh="fresh-r"))
    fake.on("GET", "/v2/users/me", me_answer())
    client.complete(start["oauth_state"], CODE)
    release.set()
    thread.join(5)
    assert isinstance(box.get("error"), td.Superseded)
    assert json.loads((home / "token.json").read_text())["access_token"] == "fresh"


def test_late_manifest_is_dropped_and_old_generation_is_not_current(home, fake, clock):
    client = connected(home, fake, clock)
    fake.on(*MANIFEST, (200, manifest_doc()))
    generation = client.manifest(TRACK, "LOSSLESS", expected_s=200)["auth_generation"]
    assert client.is_current(generation) and not client.is_current(True) and not client.is_current(str(generation))
    respond, entered, release = _blocked((200, manifest_doc()))
    fake.on(*MANIFEST, respond)
    thread, box = _run(lambda: client.manifest(TRACK, "LOSSLESS", expected_s=200))
    assert entered.wait(5)
    client.clear()
    release.set()
    thread.join(5)
    assert isinstance(box.get("error"), td.Superseded) and not client.is_current(generation)
    client2 = connected(home, fake, clock)   # a new session on the same directory
    assert not client.is_current(generation) and client2.status()["state"] == "connected"


def test_terminal_refusal_fences_manifests_already_in_flight(home, fake, clock):
    client = connected(home, fake, clock)
    respond, entered, release = _blocked((200, manifest_doc()))
    fake.on(*MANIFEST, respond, (401, {}))
    thread, box = _run(lambda: client.manifest(TRACK, "LOSSLESS", expected_s=200))
    assert entered.wait(5)
    fake.on("POST", "/v1/oauth2/token", (400, {"error": "invalid_grant"}))
    with pytest.raises(td.ConnectionRequired):
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    release.set()
    thread.join(5)
    assert isinstance(box.get("error"), td.Superseded) and client.status()["state"] == "expired"


def test_a_clear_during_parsing_drops_the_manifest(home, fake, clock, monkeypatch):
    client = connected(home, fake, clock)
    parse = td.tidal.parse_mpd

    def parse_then_clear(text):
        info = parse(text)
        client.clear()
        return info
    monkeypatch.setattr(td.tidal, "parse_mpd", parse_then_clear)
    fake.on(*MANIFEST, (200, manifest_doc()))
    with pytest.raises(td.Superseded):
        client.manifest(TRACK, "LOSSLESS", expected_s=200)


def test_a_new_session_fences_the_old_generation(home, fake, clock):
    client = connected(home, fake, clock)
    old = client._generation
    client.clear()
    start = client.connect()
    fake.on("POST", "/v1/oauth2/token", token_answer())
    fake.on("GET", "/v2/users/me", me_answer())
    client.complete(start["oauth_state"], CODE)
    assert not client.is_current(old) and client.is_current(client._generation)


def test_cancelled_and_deadline_operations_send_nothing(home, fake, clock):
    client = connected(home, fake, clock)
    cancel = threading.Event()
    cancel.set()
    with pytest.raises(td.Cancelled):
        client.manifest(TRACK, "LOSSLESS", expected_s=200, cancel=cancel)
    for bad in (0, -1, 301, float("nan"), True, "5"):
        with pytest.raises(td.RequestRefused):
            client.manifest(TRACK, "LOSSLESS", expected_s=200, deadline_s=bad)
    assert fake.calls == []


# ---------- manifest ----------

def test_full_manifest_is_parsed_for_the_materializer(home, fake, clock, caplog):
    caplog.set_level(logging.DEBUG)
    client = connected(home, fake, clock)
    fake.on(*MANIFEST, (200, manifest_doc()))
    info = client.manifest(TRACK, "LOSSLESS", expected_s=201.5)
    (call,) = fake.calls
    assert (call.method, call.host, call.path) == ("GET", "openapi.tidal.com", f"/v2/trackManifests/{TRACK}")
    assert call.query == {"adaptive": "false", "formats": "FLAC", "manifestType": "MPEG_DASH", "uriScheme": "DATA",
                          "usage": "PLAYBACK"}
    assert call.headers["Authorization"] == f"Bearer {ACCESS}" and call.headers["Accept"] == "application/vnd.api+json"
    assert info["kind"] == "dash" and info["init"] == f"{CDN}/0.mp4?token=x" and len(info["media"]) == 20
    assert info["media"][0] == f"{CDN}/1.mp4?token=x" and info["duration"] == 200 and info["sample_rate"] == 44100
    assert {k: info[k] for k in ("quality", "format", "presentation", "drm")} == \
        {"quality": "LOSSLESS", "format": "FLAC", "presentation": "FULL", "drm": False}
    assert client.is_current(info["auth_generation"]) and ACCESS not in caplog.text and "token=x" not in caplog.text
    assert client.status()["playback"] == "unverified"   # a manifest is not played audio


def test_hi_res_asks_for_flac_hires(home, fake, clock):
    client = connected(home, fake, clock)
    fake.on(*MANIFEST, (200, manifest_doc(mpd(rate=96000), formats=["FLAC_HIRES"])))
    info = client.manifest(TRACK, "HI_RES_LOSSLESS", expected_s=200)
    assert fake.calls[0].query["formats"] == "FLAC_HIRES" and info["format"] == "FLAC_HIRES"


def _nonutf8():
    return b"\xff\xfe<MPD/>"


@pytest.mark.parametrize("doc, reason", [
    (manifest_doc(trackPresentation="PREVIEW"), "preview"),
    (manifest_doc(trackPresentation=DROP), "preview"),
    (manifest_doc(previewReason="FULL_REQUIRES_SUBSCRIPTION"), "preview"),
    (manifest_doc(previewReason=None), "preview"),
    (manifest_doc(drmData={"drmSystem": "WIDEVINE", "licenseUrl": "https://x"}), "encrypted"),
    (manifest_doc(drmData=None), "encrypted"),
    (manifest_doc(drmData={}), "encrypted"),
    (manifest_doc(track="75413017"), "track"),
    (manifest_doc(kind="tracks"), "track"),
    (manifest_doc(formats=["AACLC"]), "unsupported_format"),
    (manifest_doc(formats=["FLAC", "FLAC_HIRES"]), "unsupported_format"),
    (manifest_doc(formats=DROP), "unsupported_format"),
    (manifest_doc(uri="https://manifest.tidal.com/x.mpd"), "manifest"),
    (manifest_doc(uri="data:application/dash+xml;base64,@@@"), "manifest"),
    (manifest_doc(uri="data:application/dash+xml,<MPD/>"), "manifest"),
    (manifest_doc(text=_nonutf8()), "manifest"),
    (manifest_doc(text='<!DOCTYPE MPD [<!ENTITY x "y">]>' + mpd().split("?>", 1)[1]), "manifest"),
    (manifest_doc(text=mpd(extra='<ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011"/>')),
     "encrypted"),
    (manifest_doc(text=mpd(host="https://cdn.evil.example/x")), "url"),
    (manifest_doc(text=mpd(seconds=30)), "preview"),
    (manifest_doc(text=mpd(seconds=150)), "duration"),
    (manifest_doc(text=mpd(rate=96000)), "quality"),
    (manifest_doc(text=mpd().replace('codecs="flac"', 'codecs="mp4a.40.2"')), "not_flac"),
])
def test_manifest_refusals(home, fake, clock, doc, reason):
    client = connected(home, fake, clock)
    fake.on(*MANIFEST, (200, doc))
    with pytest.raises(td.StreamRefused) as e:
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert e.value.reason == reason and e.value.provider == "td" and len(fake.calls) == 1


@pytest.mark.parametrize("body", [b"[]", b"{}", b'{"data": {"id": "1", "type": "trackManifests"}}', b"nope",
                                  b'{"data": {"id": "75413016", "type": "trackManifests", "attributes": []}}'])
def test_malformed_manifest_answers(home, fake, clock, body):
    client = connected(home, fake, clock)
    fake.on(*MANIFEST, (200, body))
    with pytest.raises(td.ProtocolError):
        client.manifest(TRACK, "LOSSLESS", expected_s=200)


@pytest.mark.parametrize("answer, error, reason", [
    ((403, {"errors": [{"code": "GEO_RESTRICTED", "status": "403", "detail": "leak"}]}), td.StreamRefused,
     "geo_restricted"),
    ((403, {"errors": [{"code": "PURCHASE_REQUIRED", "status": "403"}]}), td.StreamRefused, "purchase_required"),
    ((403, {"errors": [{"code": "SOMETHING_NEW", "status": "403"}]}), td.StreamRefused, "not_entitled"),
    ((404, {"errors": [{"code": "CONTENT_NOT_FOUND", "status": "404"}]}), td.StreamRefused, "not_found"),
    ((429, {}, {"Retry-After": "12"}), td.Unavailable, "rate_limited"),
    ((500, b"boom"), td.Unavailable, "http_500"),
    ((301, b"", {"Location": "https://openapi.tidal.com/v2/trackManifests/1"}), td.RequestRefused, "redirect"),
    ((200, b"x" * (2 * 1024 * 1024 + 1)), td.RequestRefused, "size"),
])
def test_manifest_error_answers(home, fake, clock, answer, error, reason):
    client = connected(home, fake, clock)
    fake.on(*MANIFEST, answer)
    with pytest.raises(error) as e:
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert e.value.reason == reason and "leak" not in str(e.value) and len(fake.calls) == 1
    assert client.status()["state"] == "connected"


@pytest.mark.parametrize("track, quality, expected", [
    ("0123", "LOSSLESS", 200), ("12/../me", "LOSSLESS", 200), ("12\n", "LOSSLESS", 200), (12, "LOSSLESS", 200),
    ("https://evil.example/1", "LOSSLESS", 200), (TRACK, "HIGH", 200), (TRACK, "DOLBY_ATMOS", 200),
    (TRACK, "LOSSLESS", True), (TRACK, "LOSSLESS", float("nan")), (TRACK, "LOSSLESS", float("inf")),
    (TRACK, "LOSSLESS", 10 ** 400), (TRACK, "LOSSLESS", 0), (TRACK, "LOSSLESS", -1), (TRACK, "LOSSLESS", "200"),
    (TRACK, "LOSSLESS", None),
])
def test_manifest_arguments_are_checked_before_anything(home, fake, clock, track, quality, expected):
    client = connected(home, fake, clock)
    with pytest.raises(td.RequestRefused) as e:
        client.manifest(track, quality, expected_s=expected)
    assert e.value.reason == "argument" and fake.calls == []


def test_manifest_needs_a_session(home, fake, clock):
    client = make(home, fake, clock)
    with pytest.raises(td.ConnectionRequired) as e:
        client.manifest(TRACK, "LOSSLESS", expected_s=200)
    assert e.value.reason == "not_connected" and fake.calls == []


# ---------- clear and status ----------

def test_clear_removes_only_the_dedicated_token_file(home, fake, clock, tmp_path):
    legacy = tmp_path / "signed_sessions"
    legacy.mkdir(mode=0o700)
    (legacy / "td.json").write_text("legacy")
    client = connected(home, fake, clock)
    generation = client._generation
    status = client.clear()
    assert status["state"] == "not_connected" and not status["connected"] and status["authorization"] == "none"
    assert sorted(p.name for p in home.iterdir()) == ["config.json"]
    assert (legacy / "td.json").read_text() == "legacy" and fake.calls == []
    assert not client.is_current(generation)
    assert client.clear()["state"] == "not_connected"


def test_status_shape_uses_known_states_only(home, fake, clock):
    client = make(home, fake, clock)
    seen = {client.status()["state"]}
    seen.add(client.connect()["state"])
    fake.on("POST", "/v1/oauth2/token", token_answer())
    fake.on("GET", "/v2/users/me", me_answer())
    status = client.complete(client._pending.state, CODE)
    seen.add(status["state"])
    assert seen == {"not_connected", "pending", "connected"}
    assert set(status) == {"provider", "state", "connected", "authorization", "playback", "expires_at",
                           "pending_expires_at"}
    assert status["expires_at"].endswith("Z") and status["pending_expires_at"] == ""


def test_errors_have_the_integration_fields():
    e = td.Unavailable("TIDAL is rate limiting Reef", reason="rate_limited", status=429, retry_after=9)
    assert e.to_dict() == {"provider": "td", "code": "provider_unavailable", "reason": "rate_limited",
                           "message": "TIDAL is rate limiting Reef", "status": 429, "retryable": True,
                           "retry_after": 9}
