"""The four signed-session sources (Amazon Music, Deezer, Qobuz, Tidal) wired into Reef, offline, at the real
boundary: the actual adapters (with fake signed-session hosts and fake metadata/CDN sessions, never the network), the
registry and Settings flags, streamer's cache/fences/file serving and the Flask app's routes, connection Blueprint
included. Media are real files: the root's Deezer Blowfish and Amazon CENC fixtures (/tmp/reef-{deezer,amazon}-root-
fixture, decrypted by the adapters themselves), and a Tidal DASH stream made here with FFmpeg and converted by the
adapter. Nothing stands in for the adapters' output: every byte served is what they materialized or what the fake CDN
holds.
"""
import hashlib
import json
import os
import shutil
import subprocess
import threading
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import urlsplit

import pytest
import requests
from requests.structures import CaseInsensitiveDict

import app
import config
import errors
import settings
import sources
import streamer
from sources import amazon, deezer, qobuz, signed_session, tidal
from sources import gateway_audio as audio

FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"
DZ_FIXTURE = Path("/tmp/reef-deezer-root-fixture")
AM_FIXTURE = Path("/tmp/reef-amazon-root-fixture")
needs_ffmpeg = pytest.mark.skipif(not (os.path.exists(FFMPEG) and os.path.exists(FFPROBE)), reason="needs ffmpeg")

FLAGS = {"am": "amazon_music", "dz": "deezer", "qb": "qobuz_web", "td": "tidal_web"}
ALL14 = ["yt", "mc", "nd", "js", "sc", "sp", "ap", "bg", "ml", "gn", "am", "dz", "qb", "td"]
TICKET = "tkt_SECRET_9f8e7d6c5b4a"
LEAKS = (TICKET, "SECRET", "hdnea", "Signature", "Key-Pair-Id", "X-Zarz", "zarz", "/tmp", "/private", "/var/",
         "reef-audio-", "sha256", "materialized", "Traceback")

DZ = "3135556"  # the root fixture's track id: its Blowfish key is the vector's
DZ_CDN = "https://e-cdns-proxy-a.dzcdn.net/mobile/1/abcdef0123456789abcdef0123456789"
DZ_TOKEN = "hdnea=exp=1792729337~acl=*~hmac=c2VjcmV0LXNpZw"
AM = "B0CXYZ1234"
AM_CDN = "https://d2a8k1x9w3mq7z.cloudfront.net/v/flac/abcdef0123456789"
AM_KEY = "00112233445566778899aabbccddeeff"  # the root fixture's public key, never an owner's
TD = "77646168"
TD_CDN = "https://sp-ad-fa.audio.tidal.com/mediatracks/CAEaKAgDEiQ"
TD_TOKEN = "token=1792729337~c2VjcmV0LXNpZw"
QB = "64868955"
QB_CDN = ("https://streaming-qobuz-std.akamaized.net/file?uid=7&eid=64868955&fmt=6&profile=raw&app_id=798273057"
          "&etsp=1900000000&hmac=SECRETHMAC0123")
NOW = 1_800_000_000


# ---------- media (real files) ----------

def _ff(*args, cwd=None):
    subprocess.run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", *args], cwd=cwd, check=True)


def pcm_sha(data, tmp):
    p = Path(tmp) / f"pcm-{hashlib.sha256(data).hexdigest()[:12]}.flac"
    p.write_bytes(data)
    out = subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-i", f"file:{p}", "-map", "0:a:0", "-f",
                          "s16le", "-"], check=True, capture_output=True).stdout
    return hashlib.sha256(out).hexdigest()


@pytest.fixture(scope="session")
def dz_media():
    if not (DZ_FIXTURE / "vector.json").exists():
        pytest.skip("needs the root fixture /tmp/reef-deezer-root-fixture")
    vector = json.loads((DZ_FIXTURE / "vector.json").read_text())
    plain, patterned = (DZ_FIXTURE / "plain.flac").read_bytes(), (DZ_FIXTURE / "patterned.bin").read_bytes()
    assert hashlib.sha256(plain).hexdigest() == vector["plain_sha256"] and vector["track_id"] == DZ
    assert hashlib.sha256(patterned).hexdigest() == vector["patterned_sha256"]
    return {"plain": plain, "patterned": patterned}


@pytest.fixture(scope="session")
def dz_other(tmp_path_factory, dz_media):
    """Another real 5 s FLAC (different noise), patterned with the same key by /usr/bin/openssl: a changed rebuild."""
    if not os.path.exists("/usr/bin/openssl"):
        pytest.skip("needs /usr/bin/openssl")
    d = tmp_path_factory.mktemp("dz-other")
    _ff("-f", "lavfi", "-i", "anoisesrc=color=brown:seed=11:sample_rate=44100:duration=5", "-ac", "2", "-c:a",
        "flac", "-sample_fmt", "s16", str(d / "other.flac"))
    plain = (d / "other.flac").read_bytes()
    key = deezer.blowfish_key(DZ).hex()
    out = bytearray()
    for i in range(0, len(plain), 2048):
        block = plain[i:i + 2048]
        if (i // 2048) % 3 == 0 and len(block) == 2048:
            block = subprocess.run(["/usr/bin/openssl", "enc", "-bf-cbc", "-K", key, "-iv", "0001020304050607",
                                    "-nopad"], input=block, capture_output=True, check=True).stdout
        out += block
    return {"plain": plain, "patterned": bytes(out)}


@pytest.fixture(scope="session")
def am_media():
    if not (AM_FIXTURE / "vector.json").exists():
        pytest.skip("needs the root fixture /tmp/reef-amazon-root-fixture")
    vector = json.loads((AM_FIXTURE / "vector.json").read_text())
    enc = (AM_FIXTURE / "encrypted.mp4").read_bytes()
    assert hashlib.sha256(enc).hexdigest() == vector["encrypted_sha256"] and vector["key_hex"] == AM_KEY
    return {"encrypted": enc, "flac": (AM_FIXTURE / "decrypted.flac").read_bytes()}


@pytest.fixture(scope="session")
def td_media(tmp_path_factory):
    """A real 8 s 16/44.1 FLAC-in-DASH stream (FFmpeg), with Tidal's absolute signed segment URLs."""
    if not os.path.exists(FFMPEG):
        pytest.skip("needs ffmpeg")
    d = tmp_path_factory.mktemp("td-dash")
    _ff("-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100:duration=8", "-ac", "2", "-c:a", "flac",
        "-sample_fmt", "s16", "-f", "dash", "-seg_duration", "4", "-use_template", "1", "-use_timeline", "1",
        "-init_seg_name", "init.mp4", "-media_seg_name", "seg-$Number$.m4s", "out.mpd", cwd=d)
    segs = sorted(d.glob("seg-*.m4s"), key=lambda p: int(p.stem.split("-")[1]))
    mpd = (d / "out.mpd").read_text()
    mpd = mpd.replace('initialization="init.mp4"', f'initialization="{TD_CDN}/0.mp4?{TD_TOKEN}"')
    mpd = mpd.replace('media="seg-$Number$.m4s"', f'media="{TD_CDN}/$Number$.mp4?{TD_TOKEN}"')
    cdn = {f"{TD_CDN}/0.mp4": (d / "init.mp4").read_bytes()}
    for i, p in enumerate(segs, 1):
        cdn[f"{TD_CDN}/{i}.mp4"] = p.read_bytes()
    return {"mpd": mpd, "cdn": cdn}


def flac_head(rate=44100, bits=16, channels=2, seconds=248):
    """A FLAC file's head (fLaC + a real STREAMINFO) and filler: what Qobuz/Deezer direct probes read."""
    x = (rate << 44) | ((channels - 1) << 41) | ((bits - 1) << 36) | rate * seconds
    info = (4096).to_bytes(2, "big") * 2 + b"\0" * 6 + x.to_bytes(8, "big") + b"\0" * 16
    return b"fLaC" + bytes([0x80]) + (34).to_bytes(3, "big") + info + b"\xff\xf8" + bytes(range(256)) * 400


# ---------- fakes ----------

class Resp:
    def __init__(self, status=200, body=b"", headers=None):
        self.status_code, self._body = status, body
        self.headers = CaseInsensitiveDict(headers or {})
        if body and status in (200, 206) and "Content-Length" not in self.headers:
            self.headers["Content-Length"] = str(len(body))
        self.closed = False

    def iter_content(self, size):
        for i in range(0, len(self._body), size):
            yield self._body[i:i + size]

    def close(self):
        self.closed = True

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def ranged(body, headers, mime="audio/flac"):
    rng = (headers or {}).get("Range") or ""
    if not rng.startswith("bytes="):
        return Resp(200, body, {"Content-Type": mime})
    a, _, b = rng[6:].partition("-")
    a = int(a)
    b = min(int(b) if b else len(body) - 1, len(body) - 1)
    return Resp(206, body[a:b + 1], {"Content-Type": mime, "Content-Range": f"bytes {a}-{b}/{len(body)}"})


class Web:
    """A metadata/CDN session: routes by full URL, then URL without query. A route is bytes (Range-served), a dict
    or list (JSON), a Resp, an exception or a callable(url, headers) -> one of those. Records every request."""

    def __init__(self, routes=None):
        self.routes = dict(routes or {})
        self.calls = []

    def _answer(self, url, headers):
        route = self.routes.get(url, self.routes.get(url.split("?")[0]))
        if callable(route) and not isinstance(route, type):
            route = route(url, headers)
        if route is None:
            return Resp(404)
        if isinstance(route, BaseException):
            raise route
        if isinstance(route, Resp):
            return route
        if isinstance(route, (dict, list)):
            return Resp(200, json.dumps(route).encode(), {"Content-Type": "application/json"})
        return ranged(route, headers)

    def get(self, url, headers=None, timeout=None, stream=False, allow_redirects=True):
        assert allow_redirects is False and stream is True and timeout
        self.calls.append(("GET", url, dict(headers or {})))
        return self._answer(url, headers or {})

    def post(self, url, data=None, headers=None, timeout=None, stream=False, allow_redirects=True):
        assert allow_redirects is False and stream is True and timeout
        self.calls.append(("POST", url, dict(headers or {})))
        return self._answer(url, headers or {})

    def urls(self):
        return [u for _, u, _ in self.calls]


class Host:
    """The signed-session host, as the app's Blueprint and every adapter see it (signed_session._default): per
    provider state, a script per (provider, path) of answers (dict / exception / callable(body)), and the calls.
    Connect never runs unless the test asks for it through the route."""

    def __init__(self):
        self.state = {k: "connected" for k in FLAGS}
        self.script = {}
        self.calls, self.connects, self.clears = [], [], []

    def add(self, provider, path, *answers):
        self.script.setdefault((provider, path), []).extend(answers)

    def status(self, provider):
        return {"state": self.state[provider], "expires_at": "2026-11-30T00:00:00Z"}

    def connect(self, provider, **_):
        self.connects.append(provider)
        self.state[provider] = "connected"
        return self.status(provider)

    def complete(self, provider, state, grant, **_):
        self.state[provider] = "connected"
        return self.status(provider)

    def clear(self, provider):
        self.clears.append(provider)
        self.state[provider] = "not_connected"
        return self.status(provider)

    def cancel_pending(self, provider, state):
        return {**self.status(provider), "cancelled": False}

    def signed_json(self, provider, method, path, *, body=None, query=None, headers=None, cancel=None,
                    deadline_s=30):
        self.calls.append((provider, method, path))
        if self.state[provider] != "connected":
            raise signed_session.ConnectionRequired(provider, "no usable session", reason="not_connected")
        queue = self.script.get((provider, path)) or []
        if not queue:
            raise AssertionError(f"unexpected signed call {provider} {path}")
        answer = queue.pop(0) if len(queue) > 1 else queue[0]
        if callable(answer) and not isinstance(answer, type):
            answer = answer(body)
        if isinstance(answer, BaseException):
            raise answer
        return answer


class CDN:
    """streamer's cookie-less checked pool: Range-served bytes per URL without query, redirects as Resp(302)."""

    def __init__(self):
        self.routes, self.calls = {}, []

    def get(self, url, headers=None, stream=False, timeout=None, allow_redirects=True):
        assert allow_redirects is False and stream is True and timeout
        self.calls.append((url, dict(headers or {})))
        route = self.routes.get(url.split("?")[0])
        if route is None:
            raise requests.ConnectionError("no route")
        return route(url, headers or {}) if callable(route) else ranged(route, headers or {})

    def hosts(self):
        return [urlsplit(u).hostname for u, _ in self.calls]


class Forbidden:
    def get(self, *a, **k):
        raise AssertionError("the legacy pool must not be used for a signed source")


def wipe():
    with streamer._lock:
        for d in (streamer._cache, streamer._gen, streamer._served, streamer._fresh_tokens, streamer._inflight):
            d.clear()


# ---------- the environment ----------

@pytest.fixture
def env(monkeypatch, tmp_path):
    """Settings in a temp file (all four flags off), the fake host as the process-wide one, streamer's pools faked,
    its caches empty; `on(key)` builds that source's actual adapter on fakes, switches its flag on and registers it
    (as a restart with the flag on would)."""
    monkeypatch.setattr(config, "SETTINGS_FILE", tmp_path / "settings.json")
    monkeypatch.setattr(config, "PASSWORD", "")
    monkeypatch.setattr(config, "OPEN", False)
    host = Host()
    monkeypatch.setattr(signed_session, "_default", host)
    cdn = CDN()
    assert streamer._checked_session.trust_env is False  # the real pool: no .netrc / environment credentials
    monkeypatch.setattr(streamer, "_checked_session", cdn)
    monkeypatch.setattr(streamer, "_session", Forbidden())
    monkeypatch.setattr(streamer, "_sleep", lambda s: None)
    clock = {"now": NOW}
    monkeypatch.setattr(streamer, "_now", lambda: clock["now"])
    queued = []
    monkeypatch.setattr(streamer._pool, "submit", lambda fn, tid: queued.append(tid))
    wipe()
    store_dir = tmp_path / "stores"
    store_dir.mkdir()
    built = {}

    def on(key, **kw):
        src = _build(key, host, str(store_dir / key), kw)
        monkeypatch.setitem(sources.SOURCES, key, src)
        monkeypatch.setitem(sources.SIGNED, key, (src, sources.SIGNED[key][1]))
        settings.update({FLAGS[key]: True})
        built[key] = src
        return src

    ns = SimpleNamespace(host=host, cdn=cdn, on=on, built=built, queued=queued, tmp=tmp_path, clock=clock,
                         client=app.app.test_client())
    yield ns
    for src in built.values():
        src.clear()
    wipe()


def _build(key, host, store_dir, kw):
    os.makedirs(store_dir, exist_ok=True)
    store = audio.Store(base_dir=store_dir)
    if key == "dz":
        api = Web({f"https://api.deezer.com/track/{DZ}": deezer_track(), **kw.get("api", {})})
        src = deezer.Deezer(host=host, store=store, session=api, cdn=Web(kw.get("cdn", {})))
    elif key == "am":
        from test_amazon import CONFIG, page, row, schema_album
        web = Web({amazon.CONFIG_URL: CONFIG, f"{amazon.SKILL}/showHome": page([row()], [schema_album()])})
        src = amazon.Amazon(host=host, store=store, session=web, cdn=Web(kw.get("cdn", {})))
    elif key == "td":
        api = Web({f"{tidal.API}/tracks/{TD}": tidal_track(kw.get("duration", 8))})
        src = tidal.Tidal(host=host, store=store, session=api, cdn=Web(kw.get("cdn", {})))
    else:
        src = qobuz.Qobuz(host=host, cdn=Web(kw.get("cdn", {})), sleep=lambda s: None, clock=lambda: NOW)
    src.fake_store = store
    return src


def deezer_track(duration=5):
    return {"id": int(DZ), "readable": True, "title": "Pink Noise Study", "title_short": "Pink Noise Study",
            "isrc": "GBDUW0000059", "link": f"https://www.deezer.com/track/{DZ}", "duration": duration,
            "explicit_lyrics": False, "contributors": [{"id": 27, "name": "Test Artist", "role": "Main"}],
            "artist": {"id": 27, "name": "Test Artist"}, "album": {"id": 302127, "title": "Studies"},
            "type": "track"}


def tidal_track(duration):
    return {"id": int(TD), "title": "Sine Study", "duration": duration, "streamReady": True, "allowStreaming": True,
            "audioQuality": "LOSSLESS", "artists": [{"name": "Test Artist", "type": "MAIN"}],
            "album": {"title": "Studies", "cover": "aa2b4c6e-1d3f-4a5b-9c7d-0e1f2a3b4c5d"}, "isrc": "USAT20000001"}


def dz_encrypted(env, patterned, times=1):
    for _ in range(times):
        env.host.add("dz", "/tickets", {"ticket_id": TICKET})
        env.host.add("dz", "/dl/dzr", {"success": True, "direct_downloadable": False,
                                       "download_url": f"{DZ_CDN}/a.flac?{DZ_TOKEN}",
                                       "requires_client_decryption": True, "deezer_encrypted": True,
                                       "deezer_format": "FLAC"})
    return env.on("dz", cdn={f"{DZ_CDN}/a.flac": patterned})


def dz_direct(env, body, url=f"{DZ_CDN}/p.flac?{DZ_TOKEN}"):
    env.host.add("dz", "/tickets", {"ticket_id": TICKET})
    env.host.add("dz", "/dl/dzr", {"success": True, "direct_downloadable": True, "direct_download_url": url,
                                   "requires_client_decryption": False, "deezer_format": "flac"})
    return env.on("dz", cdn={url.split("?")[0]: body})


def stream(env, tid, rng=None, **kw):
    return env.client.get(f"/api/stream/{tid}", headers={"Range": rng} if rng else {}, **kw)


def assert_clean(resp):
    text = resp.get_data(as_text=True)
    for leak in LEAKS:
        assert leak not in text, leak


def files_under(path):
    return [p for p in Path(path).rglob("*") if p.is_file()]


# ---------- registry, flags, list ----------

def test_fourteen_sources_with_the_four_off_by_default(env):
    assert [s.key for s in sources.ALL] == ALL14
    assert settings.SCHEMA["default_source"]["choices"] == ALL14
    for key, flag in FLAGS.items():
        assert settings.SCHEMA[flag]["type"] == "bool" and settings.get(flag) is False
        src = sources.SIGNED[key][0]
        assert not src.enabled() and key not in [r["key"] for r in env.client.get("/api/sources").get_json()]
        d = src.describe()
        assert d["can_keep"] is False and d["playback"] == "direct" and d["requires_connection"] is True
        assert d["catalog_only"] is False
    assert {getattr(config, n) for n in ("AMAZON_MUSIC", "DEEZER", "QOBUZ_WEB", "TIDAL_WEB")} == {False}


def test_flags_off_unregistered_routes_are_refused_without_any_request(env):
    for key in FLAGS:
        assert key not in sources.SOURCES
        assert env.client.get(f"/api/stream/{key}:123").status_code == 404
        assert env.client.get(f"/api/search?q=x&src={key}").status_code == 400
    assert env.host.calls == [] and env.cdn.calls == []


def test_a_switched_on_source_lists_truthfully(env):
    env.on("td")
    row = next(r for r in env.client.get("/api/sources").get_json() if r["key"] == "td")
    assert row == {"key": "td", "name": "Tidal", "can_keep": False, "codec_label": "FLAC", "catalog_only": False,
                   "playback": "direct", "requires_connection": True, "default": False}


def test_downloads_refuse_signed_tracks(env):
    env.on("dz")
    r = env.client.post("/api/download", json={"id": f"dz:{DZ}"})
    assert r.status_code in (400, 404) and env.host.calls == []


# ---------- the connections Blueprint inside the real app ----------

def test_status_lists_all_four_even_while_off_and_never_connects(env):
    env.host.state["dz"] = "verification_required"
    r = env.client.get("/api/connections")
    assert r.status_code == 200 and r.headers["Cache-Control"] == "no-store"
    rows = {c["key"]: c for c in r.get_json()["connections"]}
    assert set(rows) == set(FLAGS) and rows["dz"]["state"] == "verification_required" and rows["am"]["connected"]
    assert env.host.connects == [] and env.host.calls == []
    assert_clean(r)


@pytest.mark.parametrize("headers", [{"Origin": "https://evil.example"}, {"Sec-Fetch-Site": "cross-site"},
                                     {"Origin": "null"}])
def test_state_changing_routes_refuse_cross_site_before_the_view(env, headers):
    for method, path in (("POST", "/api/connections/td/connect"), ("DELETE", "/api/connections/td"),
                         ("POST", "/api/connections/td/complete"), ("DELETE", "/api/connections/td/pending")):
        r = env.client.open(path, method=method, headers=headers, json={"state": "abcdefgh1234", "grant": "g"})
        assert r.status_code == 403 and "cross-site" in r.get_json()["error"]
    assert env.host.connects == [] and env.host.clears == []


def test_off_tailnet_needs_reefs_password_and_its_401_is_untouched(env, monkeypatch):
    far = {"REMOTE_ADDR": "203.0.113.9"}
    assert env.client.get("/api/connections", environ_base=far).status_code == 403
    monkeypatch.setattr(config, "PASSWORD", "pw-reef")
    r = env.client.get("/api/connections", environ_base=far)
    assert r.status_code == 401 and r.headers["WWW-Authenticate"] == 'Basic realm="reef"'
    assert r.get_data(as_text=True) == "Password required" and "provider" not in r.get_data(as_text=True)
    r = env.client.get(f"/api/stream/td:{TD}", environ_base=far)
    assert r.status_code == 401 and r.get_data(as_text=True) == "Password required"
    assert env.host.calls == []


@pytest.mark.parametrize("data", [b'{"x":1}', b"nope", b'{"a":1,"a":2}', b"{" + b" " * 9000 + b"}"])
def test_connection_bodies_are_bounded_and_exact(env, data):
    r = env.client.post("/api/connections/qb/connect", data=data, content_type="application/json")
    assert r.status_code == 400 and r.get_json()["code"] == "bad_request" and r.headers["Cache-Control"] == "no-store"
    assert env.host.connects == []


# ---------- materialized files through /api/stream ----------

@needs_ffmpeg
def test_deezer_encrypted_song_plays_as_the_exact_plain_flac_with_http_ranges(env, dz_media):
    src = dz_encrypted(env, dz_media["patterned"])
    plain = dz_media["plain"]
    n = len(plain)
    r = stream(env, f"dz:{DZ}")
    assert r.status_code == 200 and r.data == plain
    assert r.headers["Content-Type"] == "audio/flac" and r.headers["Accept-Ranges"] == "bytes"
    assert r.headers["Cache-Control"] == "no-store" and r.headers["Content-Length"] == str(n)
    mid = stream(env, f"dz:{DZ}", "bytes=12345-99999")
    assert mid.status_code == 206 and mid.data == plain[12345:100000]
    assert mid.headers["Content-Range"] == f"bytes 12345-99999/{n}" and mid.headers["Content-Length"] == "87655"
    tail = stream(env, f"dz:{DZ}", "bytes=-777")
    assert tail.status_code == 206 and tail.data == plain[-777:] and tail.headers["Content-Range"] == \
        f"bytes {n - 777}-{n - 1}/{n}"
    env.clock["now"] += 3600  # an hour later (a long or paused song): the same file, no new gateway call
    open_end = stream(env, f"dz:{DZ}", f"bytes={n - 10}-")
    assert open_end.status_code == 206 and open_end.data == plain[-10:]
    past = stream(env, f"dz:{DZ}", f"bytes={n + 5}-")
    assert past.status_code == 416 and past.headers["Content-Range"] == f"bytes */{n}" and past.data == b""
    # Seeking in what was served: FFmpeg decodes from 3 s on.
    served = env.tmp / "served.flac"
    served.write_bytes(r.data)
    _ff("-ss", "3", "-i", f"file:{served}", "-t", "1", "-f", "null", "-")
    # One resolve served them all (one ticket and one gateway call).
    assert env.host.calls == [("dz", "POST", "/tickets"), ("dz", "POST", "/dl/dzr")]
    # The private file: 0600 in a 0700 directory, no network name in it.
    [path] = files_under(env.tmp / "stores" / "dz")
    assert path.stat().st_mode & 0o777 == 0o600 and path.parent.stat().st_mode & 0o777 == 0o700
    for resp in (r, mid, tail, past):
        assert str(path).encode() not in resp.data and b"reef-audio-" not in resp.data
    info = env.client.get(f"/api/stream/dz:{DZ}/info").get_json()["stream"]
    assert info["codec"] == "flac" and info["bit_depth"] == 16 and info["sample_rate"] == 44100
    assert info["channels"] == 2 and info["quality"] == "FLAC 16-bit/44.1 kHz" and info["size"] == n
    assert 4.9 < info["duration"] < 5.1
    assert_clean(env.client.get(f"/api/stream/dz:{DZ}/info"))
    src.clear()
    assert files_under(env.tmp / "stores" / "dz") == []


@needs_ffmpeg
def test_amazon_cenc_song_plays_as_its_decrypted_flac(env, am_media, monkeypatch):
    env.host.add("am", "/tickets", {"ticket_id": TICKET})
    env.host.add("am", "/dl/amazeamazeamaze", [{"audio": {"url": f"{AM_CDN}/a.mp4?Signature=x", "key": AM_KEY,
                                                          "codec": "flac", "sampleRate": 44100, "bitDepth": 16}}])
    env.on("am", cdn={f"{AM_CDN}/a.mp4": am_media["encrypted"]})
    r = stream(env, f"am:{AM}")
    assert r.status_code == 200 and r.headers["Content-Type"] == "audio/flac"
    assert pcm_sha(r.data, env.tmp) == pcm_sha(am_media["flac"], env.tmp)
    n = len(r.data)
    mid = stream(env, f"am:{AM}", "bytes=1000-2999")
    assert mid.status_code == 206 and mid.data == r.data[1000:3000]
    assert stream(env, f"am:{AM}", f"bytes={n}-").status_code == 416
    info = env.client.get(f"/api/stream/am:{AM}/info").get_json()["stream"]
    assert info["codec"] == "flac" and info["bit_depth"] == 16 and info["size"] == n
    assert AM_KEY not in json.dumps(info)


@needs_ffmpeg
def test_tidal_dash_song_is_converted_and_served(env, td_media):
    env.host.add("td", "/tickets", {"ticket_id": TICKET})
    env.host.add("td", "/dl/tid", {"data": {"trackId": int(TD), "assetPresentation": "FULL", "audioMode": "STEREO",
                                            "audioQuality": "LOSSLESS", "manifestMimeType": "application/dash+xml",
                                            "manifestHash": "h", "bitDepth": 16, "sampleRate": 44100,
                                            "manifest": __import__("base64").b64encode(
                                                td_media["mpd"].encode()).decode()}})
    env.on("td", cdn=td_media["cdn"])
    r = stream(env, f"td:{TD}")
    assert r.status_code == 200 and r.data[:4] == b"fLaC"
    sec = stream(env, f"td:{TD}", "bytes=4096-")
    assert sec.status_code == 206 and sec.data == r.data[4096:]
    info = env.client.get(f"/api/stream/td:{TD}/info").get_json()["stream"]
    assert info["quality"] == "FLAC 16-bit/44.1 kHz" and info["size"] == len(r.data)


# ---------- direct CDN files through the checked pool ----------

@needs_ffmpeg
def test_deezer_direct_flac_goes_through_the_checked_pool_with_ranges(env):
    body = flac_head(seconds=5)
    url = f"{DZ_CDN}/p.flac?{DZ_TOKEN}"
    dz_direct(env, body, url)
    env.cdn.routes[url.split("?")[0]] = body
    r = stream(env, f"dz:{DZ}", "bytes=100-299")
    assert r.status_code == 206 and r.data == body[100:300] and r.headers["Content-Type"] == "audio/flac"
    assert r.headers["Content-Range"] == f"bytes 100-299/{len(body)}" and r.headers["Cache-Control"] == "no-store"
    sent = env.cdn.calls[-1][1]
    assert set(k.lower() for k in sent) <= {"user-agent", "range"}
    info = env.client.get(f"/api/stream/dz:{DZ}/info").get_json()["stream"]
    assert info["codec"] == "flac" and info["sample_rate"] == 44100 and info["bit_depth"] == 16
    assert_clean(env.client.get(f"/api/stream/dz:{DZ}/info"))


@pytest.mark.parametrize("location, ok", [
    ("https://e-cdns-proxy-b.dzcdn.net/mobile/1/next.flac?hdnea=1", True),     # same CDN: followed
    ("https://evil.example/steal.flac", False),                                # off its hosts: refused unasked
    ("https://cdns-preview-d.dzcdn.net/stream/c-1.mp3", False),                # a preview host: refused
    ("http://e-cdns-proxy-b.dzcdn.net/mobile/1/next.flac", False),             # not https
    ("https://user@e-cdns-proxy-b.dzcdn.net/x.flac", False),                   # userinfo
])
def test_direct_redirects_are_checked_before_they_are_asked(env, location, ok):
    body = flac_head(seconds=5)
    url = f"{DZ_CDN}/p.flac?{DZ_TOKEN}"
    dz_direct(env, body, url)
    env.cdn.routes[url.split("?")[0]] = lambda u, h: Resp(302, b"", {"Location": location})
    env.cdn.routes[location.split("?")[0]] = body
    r = stream(env, f"dz:{DZ}", "bytes=0-99")
    if ok:
        assert r.status_code == 206 and r.data == body[:100]
        assert env.cdn.hosts() == ["e-cdns-proxy-a.dzcdn.net", "e-cdns-proxy-b.dzcdn.net"]
    else:
        assert r.status_code == 502 and r.get_json()["provider"] == "dz"
        assert env.cdn.hosts() == ["e-cdns-proxy-a.dzcdn.net"]  # the bad hop was never asked
        assert_clean(r)


def test_direct_redirect_chains_are_bounded(env):
    body = flac_head(seconds=5)
    url = f"{DZ_CDN}/p.flac?{DZ_TOKEN}"
    dz_direct(env, body, url)
    env.cdn.routes[url.split("?")[0]] = lambda u, h: Resp(302, b"", {"Location": url})
    r = stream(env, f"dz:{DZ}", "bytes=0-99")
    assert r.status_code == 502 and len(env.cdn.calls) == streamer._HOPS + 1


def test_qobuz_direct_flac_keeps_its_real_quality(env):
    head = flac_head(rate=96000, bits=24, seconds=248)
    from test_qobuz import TRACK
    env.host.add("qb", "/qbz/track/get", TRACK)
    env.host.add("qb", "/tickets", {"ticket_id": TICKET})
    env.host.add("qb", "/dl/qbz", {"url": QB_CDN, "bit_depth": 24, "sampling_rate": 96})
    src = env.on("qb", cdn={QB_CDN.split("?")[0]: lambda u, h: Resp(206, head, {
        "Content-Type": "audio/flac", "Content-Range": f"bytes 0-{len(head) - 1}/90000000"})})
    src.quality = "7"
    env.cdn.routes[QB_CDN.split("?")[0]] = head
    r = stream(env, f"qb:{QB}", "bytes=0-1023")
    assert r.status_code == 206 and r.data == head[:1024]
    info = env.client.get(f"/api/stream/qb:{QB}/info").get_json()["stream"]
    assert info["quality"] == "FLAC 24-bit/96 kHz" and info["bit_depth"] == 24 and info["sample_rate"] == 96000
    assert "hmac" not in json.dumps(info)


# ---------- forged, foreign or tampered entries ----------

class Forger:
    """A registered signed source (key `key`) whose resolve hands back a forged entry; usable defers to `judge`."""

    def __init__(self, key, entry, judge=None):
        self.key, self.name, self.catalog_only = key, "Forger", False
        self._entry, self._judge = entry, judge

    def enabled(self):
        return True

    def media_url(self, url, base=None, playlist=False):
        return audio.checked_url(url, deezer.CDN_HOST, base=base)

    def resolve(self, native, turn=None):
        return dict(self._entry)

    def usable(self, native, entry):
        return self._judge(native, entry) if self._judge else True

    def forget(self, native):
        pass

    def failed(self, *a):
        pass

    def track_id(self, native):
        return f"{self.key}:{native}"


@needs_ffmpeg
def test_forged_file_entries_are_refused_before_anything_is_served(env, dz_media, monkeypatch):
    real = dz_encrypted(env, dz_media["patterned"])
    entry = real.resolve(DZ)
    path = entry["file"]
    outside = env.tmp / "outside.flac"
    outside.write_bytes(dz_media["plain"])
    forged = [
        {**entry, "materialized": {**entry["materialized"], "source": "td"}},   # another provider's file
        {**entry, "materialized": {"id": "0" * 16, "source": "dz"}},            # not this publish
        {**entry, "file": str(outside)},                                        # a path outside the store
        {**entry, "file": path + "/../" + os.path.basename(path)},              # a non-canonical path
        {**entry, "url": "file://" + path},                                     # a URL on a file entry
        {**entry, "sha256": "zz"},                                              # no real SHA-256
        {**entry, "bytes": True},
        {**entry, "protocol": "progressive", "url": "file://" + path},          # a file:// URL
    ]
    for bad in forged:
        monkeypatch.setitem(sources.SOURCES, "dz", Forger("dz", bad, real.usable))
        wipe()
        r = stream(env, f"dz:{DZ}")
        assert r.status_code == 502 and r.get_json()["provider"] == "dz" and r.data != dz_media["plain"]
        assert_clean(r)
    # The very same entry for another song id isn't this song's file.
    monkeypatch.setitem(sources.SOURCES, "dz", Forger("dz", entry, real.usable))
    wipe()
    assert stream(env, "dz:999").status_code == 502
    # A file entry from a source that isn't a signed one is refused whatever it says.
    wipe()
    with pytest.raises(ValueError):
        streamer._checked_entry(SimpleNamespace(key="sc", name="SC", media_url=lambda *a, **k: None), entry)


@needs_ffmpeg
def test_a_file_swapped_for_a_symlink_or_changed_in_place_is_never_served(env, dz_media):
    dz_encrypted(env, dz_media["patterned"], times=3)
    plain = dz_media["plain"]
    assert stream(env, f"dz:{DZ}").data == plain
    [path] = files_under(env.tmp / "stores" / "dz")
    # Same inode, same size, other bytes (ctime moves): read again, refused, rebuilt from the gateway.
    with open(path, "r+b") as f:
        f.seek(len(plain) // 2)
        f.write(bytes(255 - b for b in plain[len(plain) // 2:len(plain) // 2 + 64]))
    r = stream(env, f"dz:{DZ}")
    assert r.status_code == 200 and r.data == plain
    assert [c[2] for c in env.host.calls].count("/dl/dzr") == 2
    # The live file replaced by a symlink to another file: NOFOLLOW refuses it, rebuilt again.
    [path] = files_under(env.tmp / "stores" / "dz")
    decoy = env.tmp / "decoy.flac"
    decoy.write_bytes(b"x" * os.path.getsize(path))
    os.unlink(path)
    os.symlink(decoy, path)
    r = stream(env, f"dz:{DZ}")
    assert r.status_code == 200 and r.data == plain and b"xxxx" not in r.data
    assert [c[2] for c in env.host.calls].count("/dl/dzr") == 3


@needs_ffmpeg
def test_mid_song_resume_needs_byte_identical_rebuild(env, dz_media, dz_other):
    src = dz_encrypted(env, dz_media["patterned"], times=2)
    plain = dz_media["plain"]
    assert stream(env, f"dz:{DZ}").status_code == 200
    src.fake_store.clear()  # evicted: the next mid-song request rebuilds it
    r = stream(env, f"dz:{DZ}", "bytes=50000-50999")
    assert r.status_code == 206 and r.data == plain[50000:51000]  # identical bytes: same SHA-256 + size, resumed
    # A rebuild that comes out different (another file at the same song) must not be spliced in mid-song.
    src._cdn.routes[f"{DZ_CDN}/a.flac"] = dz_other["patterned"]
    dz_encrypted(env, dz_other["patterned"])
    env.built["dz"].fake_store.clear()
    with streamer._lock:
        streamer._served[f"dz:{DZ}"] = (("file", hashlib.sha256(plain).hexdigest(), len(plain)), None)
    r = stream(env, f"dz:{DZ}", "bytes=60000-60999")
    assert r.status_code == 502 and r.get_json()["block"] == errors.EXPIRED
    # From the start (a reload) the new file plays.
    r = stream(env, f"dz:{DZ}")
    assert r.status_code == 200 and r.data == dz_other["plain"]


# ---------- connection changes, switch-off and clears racing the work ----------

@needs_ffmpeg
def test_disconnect_while_resolving_never_serves_or_caches_the_old_answer(env, dz_media):
    started, release = threading.Event(), threading.Event()

    def slow_descriptor(body):
        started.set()
        assert release.wait(10)
        return {"success": True, "direct_downloadable": False, "download_url": f"{DZ_CDN}/a.flac?{DZ_TOKEN}",
                "requires_client_decryption": True, "deezer_encrypted": True, "deezer_format": "FLAC"}

    env.host.add("dz", "/tickets", {"ticket_id": TICKET})
    env.host.add("dz", "/dl/dzr", slow_descriptor)
    env.on("dz", cdn={f"{DZ_CDN}/a.flac": dz_media["patterned"]})
    out = {}
    t = threading.Thread(target=lambda: out.setdefault("r", stream(env, f"dz:{DZ}")))
    t.start()
    assert started.wait(10)
    gone = env.client.delete("/api/connections/dz")
    assert gone.status_code == 200 and gone.get_json()["connection"]["state"] == "not_connected"
    release.set()
    t.join(30)
    r = out["r"]
    body = r.get_json()
    assert r.status_code == 409 and body["provider"] == "dz" and body["code"] == "source_unavailable"
    assert body["reason"] == "superseded" and body["block"] != "GONE" and body["retryable"] is True
    assert f"dz:{DZ}" not in streamer._cache and files_under(env.tmp / "stores" / "dz") == []
    # Disconnected now: a typed Connect answer, never YouTube advice.
    r = stream(env, f"dz:{DZ}")
    body = r.get_json()
    assert r.status_code == 409 and body["code"] == "connection_required" and body["block"] == "CONNECTION_REQUIRED"
    assert "YouTube" not in json.dumps(body) and "Connect Deezer" in body["hint"]
    # Connected again: the next play works (no stale state, no ABA).
    env.host.state["dz"] = "connected"
    env.host.add("dz", "/tickets", {"ticket_id": TICKET})
    env.host.script[("dz", "/dl/dzr")] = [slow_descriptor({})]
    r = stream(env, f"dz:{DZ}")
    assert r.status_code == 200 and r.data == dz_media["plain"]


def test_the_stale_retry_fallback_never_returns_a_superseded_answer(env, monkeypatch):
    calls = []

    def extract(track_id, foreground):
        calls.append(track_id)
        streamer.invalidate_source("td")  # the connection changed while this one was resolving
        return {"url": "https://a.audio.tidal.com/x.flac", "expires": NOW + 300, "expire": None, "duration": 8.0}

    monkeypatch.setattr(streamer, "_extract", extract)
    env.on("td")
    for foreground in (True, False):
        with pytest.raises(errors.ProviderFailure) as e:
            streamer._resolve(f"td:{TD}", foreground=foreground)
        assert e.value.reason == "superseded" and e.value.provider == "td"
    assert f"td:{TD}" not in streamer._cache
    # Unrelated sources keep the existing behaviour: a prefetch's stale resolve is still handed back.
    def bump(track_id, foreground):
        with streamer._lock:
            streamer._gen[track_id] = streamer._gen.get(track_id, 0) + 1
        return {"url": "https://x/y", "expires": NOW + 300, "expire": None, "duration": 1.0}
    monkeypatch.setattr(streamer, "_extract", bump)
    entry, how = streamer._resolve("mc:123", foreground=False)
    assert how == "miss" and entry["url"] == "https://x/y"


def test_invalidation_is_per_provider(env):
    env.on("dz")
    env.on("td")
    with streamer._lock:
        for tid in (f"dz:{DZ}", f"td:{TD}", "sc:1", "dQw4w9WgXcQ", "mc:1"):
            streamer._cache[tid] = {"url": "https://x", "expires": NOW + 300, "expire": None, "duration": 1,
                                    "gen": 1, **({"sgen": 0} if tid[:2] in FLAGS else {})}
            streamer._inflight[tid] = threading.Event()
    assert streamer.invalidate_source("td") == 1
    assert set(streamer._cache) == {f"dz:{DZ}", "sc:1", "dQw4w9WgXcQ", "mc:1"}
    assert set(streamer._inflight) == {f"dz:{DZ}", "sc:1", "dQw4w9WgXcQ", "mc:1"}
    with pytest.raises(ValueError):
        streamer.invalidate_source("sc")


@pytest.mark.parametrize("route", ["connect"])  # Complete refuses every grant (tests/test_connection_api.py)
def test_a_new_session_invalidates_only_that_provider_and_keeps_the_session(env, route):
    env.on("dz")
    env.on("td")
    with streamer._lock:
        for tid in (f"dz:{DZ}", f"td:{TD}"):
            streamer._cache[tid] = {"url": "https://x", "expires": NOW + 300, "expire": None, "duration": 1,
                                    "gen": 1, "sgen": streamer._src_gen.get(tid[:2], 0)}
    body = {} if route == "connect" else {"state": "abcdefgh1234", "grant": "grant-one-time"}
    r = env.client.post(f"/api/connections/td/{route}", json=body)
    assert r.status_code == 200 and r.get_json()["connection"]["state"] == "connected"
    assert set(streamer._cache) == {f"dz:{DZ}"} and env.host.clears == []
    assert env.host.state["td"] == "connected"


def test_a_pending_connect_invalidates_nothing(env):
    env.on("td")
    env.host.connect = lambda provider, **_: {
        "state": "pending", "auth_url": "https://api.zarz.moe/v2/verify?cb=reef%3A%2F%2Fsession-grant%3Fcb_version"
        "%3Dv2grant%26state%3Dabcdefgh1234"}
    gen = streamer._src_gen.get("td", 0)
    r = env.client.post("/api/connections/td/connect")  # a verification page is refused, never handed out
    assert r.status_code == 502 and r.get_json()["reason"] == "challenge_refused" and "auth_url" not in r.get_json()
    assert streamer._src_gen.get("td", 0) == gen
    assert_clean(r)


@needs_ffmpeg
def test_switching_off_in_settings_stops_the_source_at_once(env, dz_media):
    dz_encrypted(env, dz_media["patterned"])
    assert stream(env, f"dz:{DZ}").status_code == 200
    r = env.client.patch("/api/settings", json={"deezer": False})
    assert r.status_code == 200
    assert f"dz:{DZ}" not in streamer._cache and files_under(env.tmp / "stores" / "dz") == []
    r = stream(env, f"dz:{DZ}")
    body = r.get_json()
    assert r.status_code == 502 and body["provider"] == "dz" and body["reason"] == "off" and r.data[:4] != b"fLaC"
    assert env.client.get(f"/api/stream/dz:{DZ}/info").get_json()["stream"] is None


def record_bodies(monkeypatch):
    """Every _FileBody made from here on, in order: one exists only once its file was opened and hashed."""
    bodies, real = [], streamer._FileBody

    class Recording(real):
        def __init__(self, *a):
            super().__init__(*a)
            bodies.append(self)

    monkeypatch.setattr(streamer, "_FileBody", Recording)
    return bodies


@needs_ffmpeg
def test_clear_during_a_blocked_read_emits_nothing_more_and_closes(env, dz_media, monkeypatch):
    dz_encrypted(env, dz_media["patterned"])
    assert stream(env, f"dz:{DZ}").status_code == 200
    bodies = record_bodies(monkeypatch)
    reading, go = threading.Event(), threading.Event()
    body_reads = []
    real_pread = streamer._pread

    def pread(fd, n, at):
        if bodies:  # the body's own reads (the request's hash reads all came before its body existed)
            body_reads.append((n, at))
            if len(body_reads) == 2:
                reading.set()
                assert go.wait(10)
        return real_pread(fd, n, at)

    monkeypatch.setattr(streamer, "_pread", pread)
    r = stream(env, f"dz:{DZ}", buffered=False)
    assert r.status_code == 200
    it = iter(r.response)
    got = [next(it)]
    out = {}
    t = threading.Thread(target=lambda: out.setdefault("rest", list(it)))
    t.start()
    assert reading.wait(10)
    env.client.delete("/api/connections/dz")  # the clear lands while the body's second read is blocked
    go.set()
    t.join(10)
    assert out["rest"] == [] and got[0] == dz_media["plain"][:streamer._CHUNK]
    assert body_reads == [(streamer._CHUNK, 0), (streamer._CHUNK, streamer._CHUNK)]
    r.close()
    assert len(bodies) == 1 and bodies[0].fd is None


@needs_ffmpeg
def test_responses_close_their_descriptor_on_every_path(env, dz_media, monkeypatch):
    dz_encrypted(env, dz_media["patterned"])
    bodies, real = [], streamer._FileBody

    class Recording(real):
        def __init__(self, *a):
            super().__init__(*a)
            bodies.append(self)

    monkeypatch.setattr(streamer, "_FileBody", Recording)
    assert stream(env, f"dz:{DZ}").status_code == 200  # materialized and verified before counting
    bodies.clear()
    opened, real_open, closed, real_close = [], os.open, [], os.close

    def opening(path, flags, *a, **k):
        fd = real_open(path, flags, *a, **k)
        if flags & os.O_NOFOLLOW and flags & os.O_NONBLOCK:  # streamer's serving opens only
            opened.append(fd)
        return fd

    monkeypatch.setattr(streamer.os, "open", opening)
    monkeypatch.setattr(streamer.os, "close", lambda fd: closed.append(fd) or real_close(fd))
    n = len(dz_media["plain"])
    stream(env, f"dz:{DZ}", buffered=False).close()           # never iterated
    r = stream(env, f"dz:{DZ}", "bytes=0-", buffered=False)  # partly read
    next(iter(r.response))
    r.close()
    stream(env, f"dz:{DZ}", "bytes=-100")                      # suffix, read whole
    stream(env, f"dz:{DZ}", f"bytes={n + 1}-")                 # 416
    assert len(bodies) == 3 and all(b.fd is None for b in bodies)
    assert len(opened) == 4 and all(closed.count(fd) >= opened.count(fd) for fd in opened)


@needs_ffmpeg
def test_clear_while_the_file_is_being_verified_fails_closed(env, dz_media, monkeypatch):
    dz_encrypted(env, dz_media["patterned"])
    assert stream(env, f"dz:{DZ}").status_code == 200
    bodies = record_bodies(monkeypatch)
    real_pread = streamer._pread
    hashed = []

    def pread(fd, n, at):
        if not bodies and not hashed:  # the request's first hash read: the connection goes away meanwhile
            streamer.invalidate_source("dz")
        hashed.append(n)
        return real_pread(fd, n, at)

    monkeypatch.setattr(streamer, "_pread", pread)
    r = stream(env, f"dz:{DZ}")
    assert r.status_code == 409 and r.get_json()["reason"] == "superseded" and r.data[:4] != b"fLaC"
    assert bodies == [] and hashed


@needs_ffmpeg
def test_every_request_hashes_its_own_fresh_descriptor_before_answering(env, dz_media, monkeypatch):
    dz_encrypted(env, dz_media["patterned"])
    plain = dz_media["plain"]
    n = len(plain)
    assert stream(env, f"dz:{DZ}").data == plain
    bodies = record_bodies(monkeypatch)
    real_pread, reads = streamer._pread, []
    monkeypatch.setattr(streamer, "_pread", lambda fd, k, at: reads.append((fd, k, at, len(bodies))) or
                        real_pread(fd, k, at))
    for rng, want in (("bytes=100-199", plain[100:200]), ("bytes=-50", plain[-50:]), (None, plain)):
        reads.clear()
        before = len(bodies)
        r = stream(env, f"dz:{DZ}", rng)
        assert r.status_code == (206 if rng else 200) and r.data == want
        hash_reads = [(fd, k, at) for fd, k, at, made in reads if made == before]
        body_reads = [(fd, k, at) for fd, k, at, made in reads if made > before]
        # The whole file, from offset 0, in bounded chunks, before the body existed; then the body, same descriptor.
        assert sum(k for _, k, _ in hash_reads) == n and [at for _, _, at in hash_reads][0] == 0
        assert all(k <= 1024 * 1024 for _, k, _ in hash_reads)
        assert {fd for fd, _, _ in hash_reads} == {fd for fd, _, _ in body_reads}
    # One materialization served them all: hashing never fetched or converted the song again.
    assert [c[2] for c in env.host.calls].count("/dl/dzr") == 1
    assert not hasattr(streamer, "_verified")


@needs_ffmpeg
def test_same_inode_corruption_with_an_unchanged_identity_is_refused_and_rebuilt(env, dz_media, monkeypatch):
    dz_encrypted(env, dz_media["patterned"], times=2)
    plain = dz_media["plain"]
    assert stream(env, f"dz:{DZ}").data == plain
    [path] = files_under(env.tmp / "stores" / "dz")
    was = os.stat(path)
    with open(path, "r+b") as f:  # same inode, same size, other bytes
        f.seek(len(plain) // 3)
        f.write(bytes(255 - b for b in plain[len(plain) // 3:len(plain) // 3 + 64]))
    real_fstat = os.fstat

    def fstat(fd):  # even an identity (dev, inode, size, mtime, ctime) that claims nothing changed
        st = real_fstat(fd)
        if (st.st_dev, st.st_ino) != (was.st_dev, was.st_ino):
            return st
        return SimpleNamespace(st_mode=st.st_mode, st_uid=st.st_uid, st_dev=st.st_dev, st_ino=st.st_ino,
                               st_size=st.st_size, st_mtime_ns=was.st_mtime_ns, st_ctime_ns=was.st_ctime_ns)

    monkeypatch.setattr(streamer.os, "fstat", fstat)
    r = stream(env, f"dz:{DZ}", "bytes=1000-1999")
    assert r.status_code == 206 and r.data == plain[1000:2000]
    assert [c[2] for c in env.host.calls].count("/dl/dzr") == 2


@needs_ffmpeg
def test_a_fifo_swapped_in_at_the_actual_open_never_blocks_and_is_rebuilt(env, dz_media, monkeypatch):
    dz_encrypted(env, dz_media["patterned"], times=2)
    plain = dz_media["plain"]
    assert stream(env, f"dz:{DZ}").data == plain
    [path] = files_under(env.tmp / "stores" / "dz")
    real_open, real_close = os.open, os.close
    opened, closed, swapped = [], [], []

    def opening(name, flags, *a, **k):
        if str(name) == str(path) and flags & os.O_NOFOLLOW and not swapped:
            # Checked before the real open, so a missing flag fails here instead of hanging on the FIFO.
            assert flags & os.O_NONBLOCK and flags & getattr(os, "O_CLOEXEC", 0) == getattr(os, "O_CLOEXEC", 0)
            os.unlink(path)  # the live file becomes a FIFO after every check that ran before the open
            os.mkfifo(path, 0o600)
            swapped.append(True)
        fd = real_open(name, flags, *a, **k)
        if flags & os.O_NOFOLLOW and flags & os.O_NONBLOCK:  # streamer's serving opens only
            opened.append(fd)
        return fd

    monkeypatch.setattr(streamer.os, "open", opening)
    monkeypatch.setattr(streamer.os, "close", lambda fd: closed.append(fd) or real_close(fd))
    r = stream(env, f"dz:{DZ}")
    assert swapped and r.status_code == 200 and r.data == plain
    r.close()
    assert [c[2] for c in env.host.calls].count("/dl/dzr") == 2
    assert len(opened) == 2 and all(closed.count(fd) >= opened.count(fd) for fd in opened)


def test_invalidation_clears_every_history_of_that_provider_only(env):
    env.on("dz")
    env.on("td")
    served_only, fresh_only = f"dz:{DZ}", "dz:999"  # in neither the cache nor in flight
    others = (f"td:{TD}", "sc:1", "dQw4w9WgXcQ", "mc:1")
    with streamer._lock:
        streamer._served[served_only] = (("file", "oldsha", 99), None)
        streamer._fresh_tokens[fresh_only] = ("oldtoken",)
        streamer._gen[served_only] = 5
        for tid in others:
            streamer._served[tid] = (("x", "y", 1), None)
            streamer._fresh_tokens[tid] = ("t",)
            streamer._gen[tid] = 3
    sgen = streamer._src_gen.get("dz", 0)
    assert streamer.invalidate_source("dz") == 0
    assert set(streamer._served) == set(streamer._fresh_tokens) == set(others)
    assert streamer._gen[served_only] == 6 and streamer._gen[fresh_only] == 1
    assert all(streamer._gen[tid] == 3 for tid in others) and streamer._src_gen["dz"] == sgen + 1


@needs_ffmpeg
@pytest.mark.parametrize("change", ["reconnect", "new_session"])
def test_a_reconnect_starts_from_none_of_the_old_sessions_history(env, dz_media, change):
    dz_encrypted(env, dz_media["patterned"], times=2)
    env.on("td")
    tid = f"dz:{DZ}"
    r = env.client.get(f"/api/stream/{tid}?fresh=tok1")
    assert r.status_code == 200 and streamer.last_timing.get("fresh") == 1
    assert tid in streamer._served and streamer._fresh_tokens[tid] == ("tok1",)
    with streamer._lock:
        streamer._served[f"td:{TD}"] = (("x", "y", 1), None)
        streamer._fresh_tokens[f"td:{TD}"] = ("t",)
    if change == "reconnect":
        assert env.client.delete("/api/connections/dz").status_code == 200
    assert env.client.post("/api/connections/dz/connect").get_json()["connection"]["state"] == "connected"
    assert tid not in streamer._served and tid not in streamer._fresh_tokens and tid not in streamer._cache
    assert streamer._served[f"td:{TD}"] == (("x", "y", 1), None) and streamer._fresh_tokens[f"td:{TD}"] == ("t",)
    # The old session's token means nothing to the new one: it is acted on again, and the song plays.
    r = env.client.get(f"/api/stream/{tid}?fresh=tok1")
    assert r.status_code == 200 and r.data == dz_media["plain"] and streamer.last_timing.get("fresh") == 1


def change_connection(env, change):
    """A disconnect, a disconnect + reconnect, or a switch off and on again: each moves dz's generation."""
    if change == "off_on":
        assert env.client.patch("/api/settings", json={"deezer": False}).status_code == 200
        assert env.client.patch("/api/settings", json={"deezer": True}).status_code == 200
        return
    assert env.client.delete("/api/connections/dz").status_code == 200
    if change == "reconnect":
        assert env.client.post("/api/connections/dz/connect").status_code == 200


@pytest.mark.parametrize("change", ["disconnect", "reconnect", "off_on"])
def test_a_connection_change_during_a_blocked_cdn_open_answers_superseded(env, change):
    data = flac_head(seconds=5)
    url = f"{DZ_CDN}/p.flac?{DZ_TOKEN}"
    dz_direct(env, data, url)
    asked, release, answers = threading.Event(), threading.Event(), []

    def slow(u, h):
        resp = ranged(data, h)
        answers.append(resp)
        asked.set()
        assert release.wait(10)
        return resp

    env.cdn.routes[url.split("?")[0]] = slow
    out = {}
    t = threading.Thread(target=lambda: out.setdefault("r", stream(env, f"dz:{DZ}", "bytes=0-")))
    t.start()
    assert asked.wait(10)
    change_connection(env, change)
    release.set()
    t.join(30)
    r = out["r"]
    body = r.get_json()
    assert r.status_code == 409 and body["provider"] == "dz" and body["reason"] == "superseded"
    assert len(answers) == 1 and answers[0].closed and len(env.cdn.calls) == 1 and b"fLaC" not in r.data
    assert f"dz:{DZ}" not in streamer._served
    assert_clean(r)


class Blocking(Resp):
    """An upstream body that blocks before its second chunk until `go` is set."""

    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.reading, self.go = threading.Event(), threading.Event()

    def iter_content(self, size):
        it = super().iter_content(size)
        yield next(it)
        self.reading.set()
        assert self.go.wait(10)
        yield from it


@pytest.mark.parametrize("change", ["disconnect", "reconnect", "off_on"])
def test_a_connection_change_during_a_blocked_direct_read_emits_nothing_more(env, change):
    data = flac_head(seconds=5)
    url = f"{DZ_CDN}/p.flac?{DZ_TOKEN}"
    dz_direct(env, data, url)
    answers = []

    def blocking(u, h):
        resp = ranged(data, h)
        answers.append(Blocking(resp.status_code, resp._body, dict(resp.headers)))
        return answers[-1]

    env.cdn.routes[url.split("?")[0]] = blocking
    r = stream(env, f"dz:{DZ}", buffered=False)
    assert r.status_code == 200 and r.headers["Content-Length"] == str(len(data))
    it = iter(r.response)
    first = next(it)
    assert first == data[:streamer._CHUNK]
    out = {}
    t = threading.Thread(target=lambda: out.setdefault("rest", list(it)))
    t.start()
    assert answers[0].reading.wait(10)
    change_connection(env, change)  # lands while the upstream read is blocked
    answers[0].go.set()
    t.join(10)
    assert out["rest"] == [], "the old direct response emitted bytes after its connection changed"
    r.close()
    assert len(answers) == 1 and answers[0].closed and len(env.cdn.calls) == 1


def test_a_connection_change_between_redirect_hops_asks_nothing_more(env):
    data = flac_head(seconds=5)
    url = f"{DZ_CDN}/p.flac?{DZ_TOKEN}"
    nxt = "https://e-cdns-proxy-b.dzcdn.net/mobile/1/next.flac?hdnea=1"
    dz_direct(env, data, url)
    hops = []

    def redirect(u, h):
        hops.append(Resp(302, b"", {"Location": nxt}))
        streamer.invalidate_source("dz")  # the connection changes while the first hop is out
        return hops[-1]

    env.cdn.routes[url.split("?")[0]] = redirect
    env.cdn.routes[nxt.split("?")[0]] = data
    r = stream(env, f"dz:{DZ}", "bytes=0-99")
    assert r.status_code == 409 and r.get_json()["reason"] == "superseded"
    assert env.cdn.hosts() == ["e-cdns-proxy-a.dzcdn.net"] and hops[0].closed


class Counting(Resp):
    closes = 0

    def close(self):
        super().close()
        self.closes += 1


def test_a_direct_response_closes_its_upstream_once_on_every_path(env):
    data = flac_head(seconds=5)
    url = f"{DZ_CDN}/p.flac?{DZ_TOKEN}"
    dz_direct(env, data, url)
    answers = []

    def answer(u, h):
        resp = ranged(data, h)
        answers.append(Counting(resp.status_code, resp._body, dict(resp.headers)))
        return answers[-1]

    env.cdn.routes[url.split("?")[0]] = answer
    # Never iterated, as a WSGI server holds it (the test client always pulls a first chunk): closed before its
    # generator ever ran.
    with app.app.test_request_context(f"/api/stream/dz:{DZ}"):
        resp = streamer.proxy(f"dz:{DZ}")
    resp.get_app_iter({"REQUEST_METHOD": "GET"}).close()
    assert len(answers) == 1 and answers[0].closes == 1
    head = env.client.head(f"/api/stream/dz:{DZ}")                      # HEAD: no body
    assert head.status_code == 200 and head.data == b""
    head.close()  # as a WSGI server does once it answered
    r = stream(env, f"dz:{DZ}", "bytes=0-", buffered=False)              # partly read
    next(iter(r.response))
    r.close()
    assert stream(env, f"dz:{DZ}", "bytes=10-19").data == data[10:20]  # read whole
    assert len(answers) == 4 and [a.closes for a in answers] == [1, 1, 1, 1]


def test_unsigned_bodies_never_stop_for_a_signed_providers_change(env):
    env.on("dz")
    data = bytes(range(256)) * 1024
    for entry in ({"url": "https://cf-media.sndcdn.com/x.mp3", "headers": {}, "checked": "sc",
                   "protocol": "progressive", "gen": 1},
                  {"url": "https://rr1.googlevideo.com/videoplayback?x=1", "headers": {}, "gen": 1, "dead": True}):
        assert streamer._current(entry)
        up = Resp(200, data, {"Content-Type": "audio/mpeg"})
        out = []
        for c in streamer._Body("sc:1", entry, up).chunks():
            out.append(c)
            streamer.invalidate_source("dz")  # another provider's change, mid-body
        assert b"".join(out) == data


# ---------- typed failures at /api/search and /api/stream ----------

GATEWAY_FAILURES = [
    (signed_session.ConnectionRequired("qb", "no session", reason="not_connected"), 409, "connection_required",
     "CONNECTION_REQUIRED"),
    (signed_session.VerificationRequired("qb", "verify", reason="verify"), 409, "verification_required",
     "CONNECTION_REQUIRED"),
    (signed_session.GatewayError("qb", "too many", status=429, retry_after=30), 429, "source_unavailable",
     "RATE_LIMITED"),
    (signed_session.ProviderUnavailable("qb", "down", status=503), 503, "source_unavailable", "UNKNOWN"),
    (signed_session.NetworkError("qb", "unreachable: removed video private"), 502, "source_unavailable", "NETWORK"),
    (signed_session.RequestRefused("qb", "refused", reason="redirect"), 502, "source_unavailable", "UNKNOWN"),
]


@pytest.mark.parametrize("error, http, code, block", GATEWAY_FAILURES)
def test_qobuz_search_failures_are_typed_and_bound_to_qobuz(env, error, http, code, block):
    env.host.add("qb", "/qbz/track/search", error)
    env.on("qb")
    r = env.client.get("/api/search?q=anything&src=qb")
    body = r.get_json()
    assert r.status_code == http and body["provider"] == "qb" and body["code"] == code and body["block"] == block
    assert set(body) == {"error", "block", "hint", "code", "provider", "reason", "status", "retry_after",
                         "retry_mode", "retryable"}
    assert isinstance(body["status"], int) and isinstance(body["retry_after"], int)
    assert "YouTube" not in json.dumps(body) and r.headers["Cache-Control"] == "no-store"
    if http == 429:
        assert body["retry_after"] == 30 and body["status"] == 429 and body["retryable"] is True
    assert_clean(r)


@pytest.mark.parametrize("key", ["am", "dz", "td"])
def test_stream_without_a_connection_says_connect_that_service(env, key):
    env.host.state[key] = "not_connected"
    if key == "dz":
        env.on("dz")
        tid = f"dz:{DZ}"
    elif key == "td":
        env.on("td")
        tid = f"td:{TD}"
    else:
        env.on("am")
        tid = f"am:{AM}"
    r = stream(env, tid)
    body = r.get_json()
    assert r.status_code == 409 and body["provider"] == key and body["code"] == "connection_required"
    assert body["block"] == "CONNECTION_REQUIRED" and body["retryable"] is False
    assert errors.PROVIDERS[key] in body["hint"] and "YouTube" not in json.dumps(body)
    assert env.host.connects == []  # playing never connects
    assert_clean(r)


def test_dependency_and_refusals_are_typed(env, monkeypatch):
    src = env.on("td")
    monkeypatch.setattr(src, "resolve", lambda native, turn=None: (_ for _ in ()).throw(
        tidal.DependencyMissing("Reef needs ffmpeg (FFmpeg) on the server to play this: install it",
                                reason="ffmpeg_missing")))
    r = stream(env, f"td:{TD}")
    assert r.status_code == 502 and r.get_json()["code"] == "dependency_missing" and r.get_json()["provider"] == "td"
    monkeypatch.setattr(src, "resolve", lambda native, turn=None: (_ for _ in ()).throw(
        tidal.StreamRefused("Tidal's song is not found", reason="track_not_found")))
    body = stream(env, f"td:{TD}").get_json()
    assert body["code"] == "stream_refused" and body["block"] == "GONE" and body["retryable"] is False
    # Any other exception from the source still answers typed, and without its text.
    monkeypatch.setattr(src, "resolve", lambda native, turn=None: (_ for _ in ()).throw(
        RuntimeError("/private/tmp/reef-audio-1/x.flac https://evil SECRET")))
    r = stream(env, f"td:{TD}")
    assert r.get_json()["code"] == "source_unavailable" and r.get_json()["reason"] == "internal"
    assert_clean(r)


def test_failure_binding_trusts_only_the_called_source():
    e = qobuz.ConnectionNeeded("Qobuz isn't connected", reason="not_connected")
    assert sources.failure("qb", e).provider == "qb"
    assert sources.failure("td", e).code == "source_unavailable"  # another source's error is not Tidal's
    assert sources.failure("yt", e) is None and sources.failure("sc", e) is None
    forged = errors.ProviderFailure("am", "connection_required")
    assert sources.failure("dz", forged).provider == "dz" and sources.failure("dz", forged).reason == "internal"
    with pytest.raises(ValueError):
        errors.ProviderFailure("yt", "connection_required")
    weird = errors.ProviderFailure("td", "x" * 99, reason="NOT ok!", status=True, retry_after=float("nan"),
                                   retry_mode="a b", text="see https://x/y")
    assert weird.body()["code"] == "source_unavailable" and weird.body()["reason"] == ""
    assert weird.body()["status"] == 0 and weird.body()["retry_after"] == 0 and weird.body()["retry_mode"] == ""
    assert "https" not in weird.body()["error"] and weird.http_status != 401


def test_ordinary_errors_keep_their_shape(env):
    assert errors.payload(ValueError("Video unavailable")) == {"error": "Video unavailable", "block": "GONE",
                                                               "hint": errors.hint("GONE")}


# ---------- prefetch ----------

def test_search_never_prefetches_a_signed_song_but_next_up_may(env):
    from test_qobuz import TRACK
    env.host.add("qb", "/qbz/track/search", {"tracks": {"items": [TRACK]}})
    env.on("qb")
    r = env.client.get("/api/search?q=anything&src=qb")
    assert r.status_code == 200 and [t["id"] for t in r.get_json()] == [f"qb:{QB}"]
    assert env.queued == [] and [c[2] for c in env.host.calls] == ["/qbz/track/search"]
    r = env.client.post("/api/prefetch", json={"ids": [f"qb:{QB}"] + [f"qb:{i}" for i in range(1, 9)]})
    assert r.status_code == 202 and r.get_json()["queued"] == 5 and env.queued[0] == f"qb:{QB}"
    assert env.host.connects == []


# ---------- quality metadata ----------

@pytest.mark.parametrize("field, value", [("sample_rate", True), ("sample_rate", 44100.0), ("sample_rate", 10 ** 30),
                                          ("bit_depth", 20), ("bit_depth", "16"), ("channels", 0),
                                          ("channels", 99), ("duration", float("nan")), ("duration", 10 ** 400),
                                          ("codec", "aac")])
def test_malformed_quality_fields_refuse_the_entry(field, value):
    src = SimpleNamespace(key="dz", name="Deezer", media_url=lambda u, base=None, playlist=False: u)
    entry = {"protocol": "progressive", "url": "https://a.dzcdn.net/x.flac", "mime": "audio/flac", "ext": "flac",
             "duration": 5.0, "codec": "flac", "sample_rate": 44100, "bit_depth": 16, "channels": 2}
    assert streamer._checked_entry(src, entry)["bit_depth"] == 16
    with pytest.raises((ValueError, OverflowError)):
        streamer._checked_entry(src, {**entry, field: value})


def test_unknown_quality_fields_stay_unknown():
    src = SimpleNamespace(key="sc", name="SC", media_url=lambda u, base=None, playlist=False: u)
    out = streamer._checked_entry(src, {"protocol": "progressive", "url": "https://cf-media.sndcdn.com/a.mp3",
                                        "mime": "audio/mpeg", "ext": "mp3", "duration": 5.0, "codec": "mp3"})
    assert out["sample_rate"] is None and out["bit_depth"] is None and out["channels"] is None
    out = streamer._checked_entry(src, {"protocol": "progressive", "url": "https://a.dzcdn.net/x.flac",
                                        "mime": "audio/flac", "ext": "flac", "duration": 5.0})
    assert out["codec"] is None and out["bit_depth"] is None


# ---------- Song info ----------

def test_stream_info_is_cache_only_and_quiet_for_signed_sources(env):
    env.on("td")
    r = env.client.get(f"/api/stream/td:{TD}/info")
    assert r.status_code == 200 and r.get_json()["stream"] is None and env.host.calls == []
    settings.update({"tidal_web": False})
    with streamer._lock:
        streamer._cache[f"td:{TD}"] = {"url": "", "expires": NOW + 300, "expire": None, "duration": 8, "gen": 1,
                                       "sgen": streamer._src_gen.get("td", 0), "checked": "td", "codec": "flac"}
    assert env.client.get(f"/api/stream/td:{TD}/info").get_json()["stream"] is None  # off: says nothing
