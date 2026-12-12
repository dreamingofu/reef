"""Reef's direct TIDAL connection wired in, offline, at the real boundary: the actual default connection service
(sources/provider_connections.ProviderConnections) holding the accepted direct client (sources/tidal_direct.TidalDirect)
on its own private directory, the real app's connections Blueprint and stream routes, the actual Tidal adapter, its
accepted DASH materializer with the real FFmpeg, and streamer's file serving. The only fakes are the far ends: TIDAL's
auth/API hosts (a fake adapter mounted on a real requests.Session, tests/test_tidal_direct.py), TIDAL's public
metadata and its CDN (tests/test_signed_integration.py). Nothing reaches the network and no credentials exist: the
client id, tokens and account are made up here, and the media is a sine wave FFmpeg made.
"""
import base64
import json
import os
import stat
import subprocess
import threading
from pathlib import Path

import pytest
import requests

import config
import settings
import sources
import streamer
from sources import provider_connections as pc
from sources import signed_session
from sources import tidal_direct as td
from tests.test_signed_integration import (FLAGS, LEAKS, TD, TD_CDN, _build, env, needs_ffmpeg,  # noqa: F401
                                           record_bodies, stream, td_media)
from tests.test_tidal_direct import ACCESS, CLIENT, REFRESH, Clock, Fake, manifest_doc, me_answer, token_answer

ROOT = Path(__file__).resolve().parent.parent
CODE = "auth-code_ABC.123"
TOKEN = ("POST", "/v1/oauth2/token")
ME = ("GET", "/v2/users/me")
MANIFEST = ("GET", "/v2/trackManifests/*")
SECRETS = (ACCESS, REFRESH, CODE, CLIENT, "198273645", "owner@example.com", "x@example.com")


def tokens():
    n = [0]

    def make(size):
        n[0] += 1
        return bytes((n[0] * 13 + i) % 256 for i in range(size))
    return make


class Direct:
    """The production shape: config.HISTORY_FILE in a temp dir, the real ProviderConnections as the process-wide
    default, its one TidalDirect on direct_provider_connections/tidal next to the history file (clock and transport
    faked), and the actual Tidal adapter registered with its flag on and no injected host."""

    def __init__(self, world, monkeypatch, tmp_path, *, configure=True, cdn=None, duration=8):
        self.env, self.tmp = world, tmp_path
        monkeypatch.setattr(config, "HISTORY_FILE", tmp_path / "history.json")
        self.dir = Path(pc.tidal_dir(config.HISTORY_FILE))
        if configure:
            (tmp_path / pc.DIRECT_DIR).mkdir(mode=0o700)
            td.write_config(self.dir, CLIENT)
        self.fake, self.clock = Fake(), Clock()
        http = requests.Session()
        http.mount("https://", self.fake)
        http.mount("http://", self.fake)
        self.client = td.TidalDirect(self.dir, http=http, clock=self.clock, token=tokens())
        self.host = pc.ProviderConnections(tidal=self.client)
        monkeypatch.setattr(signed_session, "_default", self.host)
        store_dir = tmp_path / "stores" / "td"
        self.src = _build("td", None, str(store_dir), {"cdn": cdn or {}, "duration": duration})
        monkeypatch.setitem(sources.SOURCES, "td", self.src)
        monkeypatch.setitem(sources.SIGNED, "td", (self.src, sources.SIGNED["td"][1]))
        settings.update({FLAGS["td"]: True})
        world.built["td"] = self.src
        self.invalidated = []
        real = streamer.invalidate_source
        monkeypatch.setattr(streamer, "invalidate_source", lambda key: self.invalidated.append(key) or real(key))

    def link(self):
        """Connect + Complete through the real routes."""
        started = self.env.client.post("/api/connections/td/connect")
        assert started.status_code == 200, started.get_json()
        body = started.get_json()
        self.fake.on(*TOKEN, token_answer())
        self.fake.on(*ME, me_answer())
        done = self.env.client.post("/api/connections/td/complete", json={"state": body["state"], "code": CODE})
        assert done.status_code == 200, done.get_json()
        return body, done.get_json()

    def manifest(self, text, **attrs):
        self.fake.on(*MANIFEST, (200, manifest_doc(text, track=TD, **attrs)))


@pytest.fixture
def direct(env, monkeypatch, tmp_path):  # noqa: F811
    return lambda **kw: Direct(env, monkeypatch, tmp_path, **kw)


def assert_private(resp):
    text = resp.get_data(as_text=True)
    for leak in (*SECRETS, "verifier", "refresh_token", "access_token"):
        assert leak not in text, leak


# ---------- the production default ----------

def test_the_real_default_is_the_direct_service_and_creates_nothing_without_setup(env, monkeypatch, tmp_path):  # noqa: F811
    monkeypatch.setattr(config, "HISTORY_FILE", tmp_path / "history.json")
    monkeypatch.setattr(signed_session, "_default", None)
    sent = []
    monkeypatch.setattr(requests.Session, "send", lambda self, r, **k: sent.append(r.url) or pytest.fail("network"))
    src = _build("td", None, str(tmp_path / "stores" / "td"), {"duration": 8})
    monkeypatch.setitem(sources.SOURCES, "td", src)
    monkeypatch.setitem(sources.SIGNED, "td", (src, sources.SIGNED["td"][1]))
    settings.update({FLAGS["td"]: True})
    env.built["td"] = src
    before = sorted(os.listdir(tmp_path))
    rows = {r["key"]: r for r in env.client.get("/api/connections").get_json()["connections"]}
    host = signed_session.default_host()
    assert isinstance(host, pc.ProviderConnections) and host._tidal_dir == str(tmp_path / pc.DIRECT_DIR / "tidal")
    assert rows["td"]["state"] == "unavailable" and rows["td"]["setup"]["reason"] == "client_id_required"
    assert rows["td"]["connection_service"] == "reef-direct-v1" and rows["td"]["playback"] == "unverified"
    for path in ("/api/connections/td/connect",):
        r = env.client.post(path)
        assert r.status_code == 409 and r.get_json()["reason"] == "client_id_required"
        assert "configure_tidal.py" in r.get_json()["hint"]
    r = stream(env, f"td:{TD}")
    body = r.get_json()
    assert r.status_code == 409 and (body["code"], body["reason"]) == ("connection_required", "setup_required")
    assert "configure_tidal.py" in body["hint"] and "Connect" not in body["error"]
    assert env.client.delete("/api/connections/td").status_code == 200
    assert sorted(os.listdir(tmp_path)) == before and sent == []  # nothing created, nothing sent
    assert src.fake_store is not None and not [p for p in (tmp_path / "stores").rglob("*") if p.is_file()]


# ---------- link, play, disconnect ----------

def test_connect_hands_out_only_the_verified_official_url_and_no_secret(direct):
    d = direct()
    r = d.env.client.post("/api/connections/td/connect")
    body = r.get_json()
    assert r.status_code == 200 and r.headers["Cache-Control"] == "no-store"
    assert set(body) == {"connection", "auth_url", "state"}
    assert body["connection"]["state"] == "pending" and body["connection"]["pending_expires_at"]
    assert body["connection"]["connection_service"] == "reef-direct-v1"
    assert len(body["state"]) == 43 and body["auth_url"].startswith("https://login.tidal.com/authorize?")
    assert "redirect_uri=reef%3A%2F%2Fprovider-oauth%2Ftd" in body["auth_url"]
    assert "scope=user.read%20playback" in body["auth_url"] and "code_challenge_method=S256" in body["auth_url"]
    from connection_api import verified_auth_url
    assert verified_auth_url(body["auth_url"], body["state"]) == body["auth_url"]
    assert "verifier" not in r.get_data(as_text=True) and d.fake.calls == [] and d.invalidated == []
    again = d.env.client.post("/api/connections/td/connect").get_json()
    assert again["state"] == body["state"]  # one pending sign-in per server
    rows = {x["key"]: x for x in d.env.client.get("/api/connections").get_json()["connections"]}
    assert rows["td"]["state"] == "pending" and "auth_url" not in rows["td"]


@needs_ffmpeg
def test_linked_tidal_plays_its_official_full_manifest_through_the_actual_materializer(direct, td_media):  # noqa: F811
    d = direct(cdn=td_media["cdn"])
    _, done = d.link()
    assert done["connection"] == {"key": "td", "name": "TIDAL", "state": "connected", "connected": True,
                                  "expires_at": done["connection"]["expires_at"], "pending_expires_at": "",
                                  "connection_service": "reef-direct-v1", "authorization": "linked",
                                  "playback": "unverified"}
    assert d.invalidated == ["td", "td"]  # a new session drops anything resolved before it
    token_call, me_call = d.fake.calls
    form = dict(x.split("=", 1) for x in token_call.body.split("&"))
    assert (token_call.host, form["grant_type"], form["code"]) == ("auth.tidal.com", "authorization_code", CODE)
    assert "Authorization" not in token_call.headers and me_call.headers["Authorization"] == f"Bearer {ACCESS}"
    assert stat.S_IMODE(os.stat(d.dir).st_mode) == 0o700
    assert stat.S_IMODE(os.stat(d.dir / "token.json").st_mode) == 0o600
    d.fake.calls.clear()

    d.manifest(td_media["mpd"])
    r = stream(d.env, f"td:{TD}")
    assert r.status_code == 200 and r.data[:4] == b"fLaC" and r.headers["Cache-Control"] == "no-store"
    assert not any(leak in str(r.headers) for leak in (*LEAKS, *SECRETS))
    [call] = d.fake.calls
    assert (call.method, call.host, call.path) == ("GET", "openapi.tidal.com", f"/v2/trackManifests/{TD}")
    assert call.query == {"adaptive": "false", "formats": "FLAC", "manifestType": "MPEG_DASH", "uriScheme": "DATA",
                          "usage": "PLAYBACK"}
    assert call.headers["Authorization"] == f"Bearer {ACCESS}"
    cdn_calls = d.src._cdn.calls
    assert cdn_calls and all(u.startswith(TD_CDN) for _, u, _ in cdn_calls)
    assert all("Authorization" not in h and ACCESS not in json.dumps(h) for _, _, h in cdn_calls)

    # Ranges from the one materialized private file; no second manifest or CDN fetch.
    n = len(r.data)
    for rng, want, code in (("bytes=4096-", r.data[4096:], 206), ("bytes=-100", r.data[-100:], 206),
                            ("bytes=10-19", r.data[10:20], 206)):
        part = stream(d.env, f"td:{TD}", rng)
        assert part.status_code == code and part.data == want
    assert stream(d.env, f"td:{TD}", f"bytes={n + 5}-").status_code == 416
    assert len(d.fake.calls) == 1
    files = [p for p in (d.tmp / "stores").rglob("*") if p.is_file()]
    assert len(files) == 1 and stat.S_IMODE(os.stat(files[0]).st_mode) == 0o600
    assert stat.S_IMODE(os.stat(files[0].parent).st_mode) == 0o700
    info = d.env.client.get(f"/api/stream/td:{TD}/info").get_json()["stream"]
    assert info["quality"] == "FLAC 16-bit/44.1 kHz" and info["size"] == n
    # The decoded audio is the DASH stream's own.
    pcm = subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", "pipe:0", "-f", "s16le", "-"],
                         input=r.data, capture_output=True, check=True).stdout
    assert len(pcm) == 8 * 44100 * 2 * 2

    # Disconnect: the private token file goes, the file and the cache with it; old records untouched.
    legacy = d.tmp / "signed_sessions"
    legacy.mkdir(mode=0o700)
    (legacy / "old.json").write_text('{"legacy": true}')
    gone = d.env.client.delete("/api/connections/td")
    assert gone.status_code == 200 and gone.get_json()["connection"]["state"] == "not_connected"
    assert gone.get_json()["connection"]["authorization"] == "none"
    assert not (d.dir / "token.json").exists() and (d.dir / "config.json").exists()
    assert (legacy / "old.json").read_text() == '{"legacy": true}'
    after = stream(d.env, f"td:{TD}")
    assert after.status_code == 409 and after.get_json()["reason"] == "not_connected"
    assert not [p for p in (d.tmp / "stores").rglob("*") if p.is_file()]
    assert len(d.fake.calls) == 1  # nothing more was asked of TIDAL


@pytest.mark.parametrize("attrs,reason", [
    ({"trackPresentation": "PREVIEW", "previewReason": "FULL_REQUIRES_SUBSCRIPTION"}, "preview"),
    ({"drmData": {"drmSystem": "WIDEVINE"}}, "encrypted"),
    ({"drmData": None}, "encrypted"),
    ({"formats": ["FLAC_HIRES"]}, "unsupported_format"),
])
def test_previews_drm_and_other_formats_are_refused_before_any_cdn_request(direct, td_media, attrs, reason):  # noqa: F811
    d = direct(cdn=td_media["cdn"])
    d.link()
    d.manifest(td_media["mpd"], **attrs)
    r = stream(d.env, f"td:{TD}")
    body = r.get_json()
    assert r.status_code in (409, 502) and (body["provider"], body["code"], body["reason"]) == \
        ("td", "stream_refused", reason)
    assert d.src._cdn.calls == [] and not [p for p in (d.tmp / "stores").rglob("*") if p.is_file()]
    assert_private(r)


def test_a_preview_length_manifest_of_a_longer_song_is_refused(direct, td_media):  # noqa: F811
    d = direct(cdn=td_media["cdn"], duration=240)  # the catalog says 4 minutes; the stream is 8 s
    d.link()
    d.manifest(td_media["mpd"])
    body = stream(d.env, f"td:{TD}").get_json()
    assert (body["code"], body["reason"]) == ("stream_refused", "preview") and d.src._cdn.calls == []


@pytest.mark.parametrize("status,payload,code,reason,http", [
    (403, {"errors": [{"code": "CLIENT_NOT_ENTITLED"}]}, "stream_refused", "client_not_entitled", 502),
    (403, {"errors": [{"code": "SOMETHING_ELSE"}]}, "stream_refused", "not_entitled", 502),
    (404, {}, "stream_refused", "not_found", 502),
    (429, {}, "source_unavailable", "rate_limited", 429),
    (503, {}, "source_unavailable", "http_503", 503),
])
def test_tidal_api_refusals_are_typed_and_carry_no_body(direct, status, payload, code, reason, http):
    d = direct()
    d.link()
    d.fake.on(*MANIFEST, (status, {**payload, "detail": "SECRET body text"}, {"Retry-After": "3"}))
    r = stream(d.env, f"td:{TD}")
    body = r.get_json()
    assert (body["code"], body["reason"]) == (code, reason) and r.status_code == http
    assert "SECRET body text" not in r.get_data(as_text=True)
    assert_private(r)


# ---------- fences without any route: a new session, a terminal refusal, a Disconnect mid-read ----------

@needs_ffmpeg
def test_a_new_session_made_outside_the_routes_retires_the_old_file(direct, td_media):  # noqa: F811
    d = direct(cdn=td_media["cdn"])
    d.link()
    d.manifest(td_media["mpd"])
    first = stream(d.env, f"td:{TD}")
    assert first.status_code == 200
    # The old session ends (TIDAL refuses its refresh for good on another call), then a second sign-in completes
    # directly on the client: no route ran, so no invalidate hook ran either.
    d.clock.advance(4000)
    d.fake.on(*TOKEN, (400, {"error": "invalid_grant"}))
    with pytest.raises(td.ConnectionRequired):
        d.host.tidal_manifest("12345", "LOSSLESS", expected_s=8)
    gen = d.client._generation
    start = d.host.connect("td")
    d.fake.on(*TOKEN, token_answer(access="acc.NEW-token_2", refresh="ref.NEW-token_2"))
    d.fake.on(*ME, me_answer())
    assert d.host.complete("td", start["oauth_state"], CODE)["state"] == "connected"
    assert d.client._generation == gen + 1 and d.invalidated == ["td", "td"]
    d.manifest(td_media["mpd"])
    again = stream(d.env, f"td:{TD}", "bytes=0-99")
    assert again.status_code == 206 and again.data == first.data[:100]
    manifests = [c for c in d.fake.calls if "trackManifests" in c.path]
    assert len(manifests) == 2 and manifests[-1].headers["Authorization"] == "Bearer acc.NEW-token_2"
    assert d.src._cdn.calls and len([u for _, u, _ in d.src._cdn.calls if u.startswith(f"{TD_CDN}/0.mp4")]) == 2


@needs_ffmpeg
def test_a_terminal_refusal_on_any_call_stops_the_cached_file_without_a_route(direct, td_media):  # noqa: F811
    d = direct(cdn=td_media["cdn"])
    d.link()
    d.manifest(td_media["mpd"])
    assert stream(d.env, f"td:{TD}").status_code == 200
    # Another manifest call (as a second song's resolve would make) finds the token expired; TIDAL refuses the
    # refresh for good: the session becomes a tombstone and the generation moves on.
    d.clock.advance(4000)
    d.fake.on(*TOKEN, (400, {"error": "invalid_grant"}))
    with pytest.raises(td.ConnectionRequired):
        d.host.tidal_manifest("12345", "LOSSLESS", expected_s=8)
    assert d.invalidated == ["td", "td"]  # no route ran
    r = stream(d.env, f"td:{TD}", "bytes=0-99")
    assert r.status_code == 409 and r.get_json()["reason"] == "expired"
    rows = {x["key"]: x for x in d.env.client.get("/api/connections").get_json()["connections"]}
    assert rows["td"]["state"] == "expired" and rows["td"]["authorization"] == "none"
    token = json.loads((d.dir / "token.json").read_text())
    assert token["dead"] is True and "access_token" not in token and "refresh_token" not in token


@needs_ffmpeg
def test_a_disconnect_on_the_client_during_a_blocked_read_emits_nothing_more(direct, td_media, monkeypatch):  # noqa: F811
    d = direct(cdn=td_media["cdn"])
    d.link()
    d.manifest(td_media["mpd"])
    full = stream(d.env, f"td:{TD}")
    assert full.status_code == 200 and len(full.data) > streamer._CHUNK
    bodies = record_bodies(monkeypatch)
    reading, go = threading.Event(), threading.Event()
    body_reads = []
    real_pread = streamer._pread

    def pread(fd, n, at):
        if bodies:
            body_reads.append((n, at))
            if len(body_reads) == 2:
                reading.set()
                assert go.wait(10)
        return real_pread(fd, n, at)

    monkeypatch.setattr(streamer, "_pread", pread)
    r = stream(d.env, f"td:{TD}", buffered=False)
    assert r.status_code == 200
    it = iter(r.response)
    got = [next(it)]
    out = {}
    t = threading.Thread(target=lambda: out.setdefault("rest", list(it)))
    t.start()
    assert reading.wait(10)
    d.client.clear()  # straight on the client: no route, no invalidate hook, only the generation moves
    go.set()
    t.join(10)
    assert out["rest"] == [] and got[0] == full.data[:streamer._CHUNK]
    r.close()
    assert len(bodies) == 1 and bodies[0].fd is None
    assert d.invalidated == ["td", "td"]


@needs_ffmpeg
def test_a_disconnect_while_materializing_publishes_nothing(direct, td_media):  # noqa: F811
    d = direct()
    d.link()
    d.manifest(td_media["mpd"])
    served = []

    def cdn(url, headers):
        served.append(url)
        if len(served) == 2:
            d.client.clear()  # mid-download, straight on the client
        return td_media["cdn"][url.split("?")[0]]

    d.src._cdn.routes.update({u: cdn for u in td_media["cdn"]})
    r = stream(d.env, f"td:{TD}")
    assert r.status_code == 409 and r.get_json()["reason"] == "superseded"
    assert not [p for p in (d.tmp / "stores").rglob("*") if p.is_file()]


# ---------- sign-in edges through the routes ----------

def test_cancel_during_the_code_exchange_fences_it_and_saves_nothing(direct):
    d = direct()
    started = d.env.client.post("/api/connections/td/connect").get_json()

    def cancel_meanwhile(_call):
        assert d.host.cancel_pending("td", started["state"])["cancelled"] is True
        return token_answer()

    d.fake.on(*TOKEN, cancel_meanwhile)
    r = d.env.client.post("/api/connections/td/complete", json={"state": started["state"], "code": CODE})
    assert r.status_code == 409 and r.get_json()["code"] == "superseded"
    assert not (d.dir / "token.json").exists() and d.invalidated == []
    assert [c.path for c in d.fake.calls] == ["/v1/oauth2/token"]  # no account check after a cancelled exchange
    assert_private(r)


def test_cancel_route_drops_the_pending_sign_in(direct):
    d = direct()
    started = d.env.client.post("/api/connections/td/connect").get_json()
    wrong = d.env.client.delete("/api/connections/td/pending", json={"state": "A" * 43}).get_json()
    assert wrong["cancelled"] is False and wrong["connection"]["state"] == "pending"
    right = d.env.client.delete("/api/connections/td/pending", json={"state": started["state"]}).get_json()
    assert right["cancelled"] is True and right["connection"]["state"] == "not_connected"
    late = d.env.client.post("/api/connections/td/complete", json={"state": started["state"], "code": CODE})
    assert late.status_code == 409 and late.get_json()["code"] == "pending_state" and d.fake.calls == []


def test_replayed_wrong_and_legacy_callbacks_never_reach_tidal(direct):
    d = direct()
    started = d.env.client.post("/api/connections/td/connect").get_json()
    bad = d.env.client.post("/api/connections/td/complete", json={"state": "B" * 43, "code": CODE})
    assert bad.status_code == 409 and bad.get_json()["reason"] == "state_mismatch"
    legacy = d.env.client.post("/api/connections/td/complete", json={"state": started["state"], "grant": "g-1"})
    assert legacy.status_code == 400
    for key in ("am", "dz", "qb"):
        other = d.env.client.post(f"/api/connections/{key}/complete", json={"state": started["state"], "code": CODE})
        assert other.status_code == 409 and other.get_json()["code"] == "setup_required"
    assert d.fake.calls == []
    d.fake.on(*TOKEN, token_answer())
    d.fake.on(*ME, me_answer())
    ok = d.env.client.post("/api/connections/td/complete", json={"state": started["state"], "code": CODE})
    assert ok.status_code == 200
    replay = d.env.client.post("/api/connections/td/complete", json={"state": started["state"], "code": CODE})
    assert replay.status_code == 409 and replay.get_json()["reason"] == "replay"
    assert len(d.fake.calls) == 2


def test_refused_code_is_typed_and_leaves_no_session(direct):
    d = direct()
    started = d.env.client.post("/api/connections/td/connect").get_json()
    d.fake.on(*TOKEN, (400, {"error": "invalid_grant", "error_description": f"SECRET {CODE}"}))
    r = d.env.client.post("/api/connections/td/complete", json={"state": started["state"], "code": CODE})
    body = r.get_json()
    assert r.status_code == 409 and body["code"] == "auth_refused" and body["provider"] == "td"
    assert "SECRET" not in r.get_data(as_text=True) and not (d.dir / "token.json").exists()
    assert_private(r)


def test_cross_site_writes_never_reach_the_client(direct):
    d = direct()
    for method, path, body in (("POST", "/api/connections/td/connect", None),
                               ("POST", "/api/connections/td/complete", {"state": "A" * 43, "code": CODE}),
                               ("DELETE", "/api/connections/td/pending", {"state": "A" * 43}),
                               ("DELETE", "/api/connections/td", None)):
        r = d.env.client.open(path, method=method, json=body, headers={"Sec-Fetch-Site": "cross-site"})
        assert r.status_code == 403
    assert d.client._pending is None and d.fake.calls == []


def test_the_signed_gateway_protocol_is_refused_even_for_tidal(direct):
    d = direct()
    d.link()
    for key in ("am", "dz", "qb", "td"):
        with pytest.raises(pc.ConnectionRequired) as e:
            d.host.signed_json(key, "POST", "/tickets", body={})
        assert e.value.reason == "setup_required"
    assert [c.path for c in d.fake.calls] == ["/v1/oauth2/token", "/v2/users/me"]


def test_logs_never_carry_secrets(direct, td_media, caplog):  # noqa: F811
    d = direct(cdn=td_media["cdn"])
    with caplog.at_level("DEBUG"):
        d.link()
        d.manifest(td_media["mpd"])
        stream(d.env, f"td:{TD}")
        d.env.client.delete("/api/connections/td")
    for leak in (*SECRETS, base64.b64encode(td_media["mpd"].encode()).decode()[:40], "token=1792729337"):
        assert leak not in caplog.text, leak


# ---------- the private directory is never source ----------

def test_the_private_directory_is_git_ignored_and_never_tracked():
    for path in ("direct_provider_connections/tidal/token.json", "direct_provider_connections/tidal/config.json",
                 "direct_provider_connections/"):
        r = subprocess.run(["git", "check-ignore", "-q", path], cwd=ROOT)
        assert r.returncode == 0, path
    tracked = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, check=True).stdout
    assert b"direct_provider_connections/" not in tracked and b"signed_sessions/" not in tracked
    assert pc.tidal_dir("/srv/reef/history.json") == "/srv/reef/direct_provider_connections/tidal"


def test_leaks_list_is_shared():
    assert "zarz" in LEAKS  # the shared integration leak list still guards the old gateway
