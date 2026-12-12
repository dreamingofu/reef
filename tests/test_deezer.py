"""Deezer (sources/deezer.py), offline: a fake signed-session host stands in for api.zarz.moe/v2, fake sessions answer
api.deezer.com and Deezer's CDN. The encrypted media is the root's independent fixture (/tmp/reef-deezer-root-fixture:
a real FFmpeg FLAC and its LibreSSL `openssl enc -bf-cbc` patterned encryption); more encrypted cases are made the same
way here with /usr/bin/openssl, never with the code under test. The adapter must turn them back into the exact
plaintext bytes (SHA-256), Range-servable by Flask's send_file. JSON shapes follow the deezer 1.3.7 extension's
parsers and Deezer's public API (docs/sources/deezer.md); nothing reaches the network.
"""
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import threading
from pathlib import Path

import pytest
import requests
from requests.structures import CaseInsensitiveDict

import settings
import sources
from sources import deezer
from sources import gateway_audio as audio
from sources import signed_session
from sources.deezer import ConnectionNeeded, DeezerError, DependencyMissing, StreamRefused, VerificationNeeded

ROOT = Path(__file__).resolve().parent.parent
FIXTURE = Path("/tmp/reef-deezer-root-fixture")
FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"
OPENSSL = "/usr/bin/openssl"
needs_ffmpeg = pytest.mark.skipif(not (os.path.exists(FFMPEG) and os.path.exists(FFPROBE)), reason="needs ffmpeg")
needs_openssl = pytest.mark.skipif(not os.path.exists(OPENSSL), reason="needs /usr/bin/openssl")

DZ = "3135556"  # the root fixture's track id: its key is the vector's
CDN = "https://e-cdns-proxy-a.dzcdn.net/mobile/1/abcdef0123456789abcdef0123456789"
TOKEN = "hdnea=exp=1792729337~acl=*~hmac=c2VjcmV0LXNpZw"
TICKET = "tkt_9f8e7d6c5b4a"
COVER = "https://e-cdns-images.dzcdn.net/images/cover/2e018122cb56986277102d2041a592c8/1000x1000-000000-80-0-0.jpg"
PREVIEW = "https://cdns-preview-d.dzcdn.net/stream/c-deda7fa9316d9e9e880d2c6207e92260-8.mp3"


def track_json(tid=DZ, duration=5, title="Pink Noise Study", **extra):
    """A public api.deezer.com /track answer (the fields formatTrack reads, plus the ones it ignores)."""
    return {"id": int(tid), "readable": True, "title": title, "title_short": title, "title_version": "",
            "isrc": "GBDUW0000059", "link": f"https://www.deezer.com/track/{tid}", "duration": duration,
            "track_position": 4, "disk_number": 1, "rank": 812345, "explicit_lyrics": False,
            "explicit_content_lyrics": 0, "explicit_content_cover": 0, "preview": PREVIEW, "bpm": 123.4,
            "contributors": [{"id": 27, "name": "Test Artist", "type": "artist", "role": "Main"},
                             {"id": 28, "name": "Guest", "type": "artist", "role": "Featured"}],
            "artist": {"id": 27, "name": "Test Artist", "type": "artist"},
            "album": {"id": 302127, "title": "Studies", "cover": "https://api.deezer.com/album/302127/image",
                      "cover_small": COVER.replace("1000x1000", "56x56"), "cover_xl": COVER,
                      "release_date": "2001-03-07", "type": "album"},
            "type": "track", **extra}


def descriptor(**extra):
    """A /dl/dzr answer for an encrypted CDN file, as resolveDownloadDescriptor reads it."""
    return {"success": True, "direct_downloadable": False, "download_url": f"{CDN}/a.flac?{TOKEN}",
            "requires_client_decryption": True, "deezer_encrypted": True, "deezer_format": "FLAC", **extra}


def plain_descriptor(**extra):
    return {"success": True, "direct_downloadable": True, "direct_download_url": f"{CDN}/p.flac?{TOKEN}",
            "requires_client_decryption": False, "deezer_format": "flac", **extra}


# ---------- media ----------

@pytest.fixture(scope="session")
def root():
    if not (FIXTURE / "vector.json").exists():
        pytest.skip("needs the root fixture /tmp/reef-deezer-root-fixture")
    vector = json.loads((FIXTURE / "vector.json").read_text())
    plain, patterned = (FIXTURE / "plain.flac").read_bytes(), (FIXTURE / "patterned.bin").read_bytes()
    assert hashlib.sha256(plain).hexdigest() == vector["plain_sha256"]
    assert hashlib.sha256(patterned).hexdigest() == vector["patterned_sha256"]
    assert vector["track_id"] == DZ
    return {"vector": vector, "plain": plain, "patterned": patterned}


def openssl_pattern(data, key_hex):
    """The root's oracle: LibreSSL encrypts each third complete 2048-byte block on its own (fresh IV, no padding)."""
    out = bytearray()
    for i in range(0, len(data), 2048):
        block = data[i:i + 2048]
        if (i // 2048) % 3 == 0 and len(block) == 2048:
            block = subprocess.run([OPENSSL, "enc", "-bf-cbc", "-K", key_hex, "-iv", "0001020304050607", "-nopad"],
                                   input=block, capture_output=True, check=True).stdout
            assert len(block) == 2048
        out += block
    return bytes(out)


@pytest.fixture(scope="session")
def short(tmp_path_factory):
    """A real 1 s FLAC (FFmpeg) and its patterned encryption by openssl."""
    if not os.path.exists(FFMPEG) or not os.path.exists(OPENSSL):
        pytest.skip("needs ffmpeg and openssl")
    d = tmp_path_factory.mktemp("dz-short")
    subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
                    "anoisesrc=color=pink:seed=7:sample_rate=44100:duration=1", "-ac", "2", "-c:a", "flac",
                    "-sample_fmt", "s16", str(d / "one.flac")], check=True)
    plain = (d / "one.flac").read_bytes()
    return {"plain": plain, "patterned": openssl_pattern(plain, deezer.blowfish_key(DZ).hex())}


def pcm_sha(path):
    out = subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-i", f"file:{path}", "-map", "0:a:0", "-f",
                          "s16le", "-"], check=True, capture_output=True).stdout
    return hashlib.sha256(out).hexdigest()


# ---------- fakes ----------

class Resp:
    def __init__(self, status=200, body=b"", headers=None, on_chunk=None, cut_at=None, length=True):
        self.status_code = status
        self.headers = CaseInsensitiveDict(headers or {})
        if length and body and "Content-Length" not in self.headers and status in (200, 206):
            self.headers["Content-Length"] = str(len(body))
        self._body = body
        self._on_chunk = on_chunk
        self._cut_at = cut_at

    def iter_content(self, size):
        for i in range(0, len(self._body), size):
            if self._cut_at is not None and i >= self._cut_at:
                raise requests.exceptions.ChunkedEncodingError("connection dropped")
            if self._on_chunk:
                self._on_chunk(i, size, len(self._body))
            yield self._body[i:i + size]

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def ranged(body, headers, mime="audio/flac"):
    m = re.fullmatch(r"bytes=(\d+)-(\d*)", headers.get("Range", "") or "")
    if not m:
        return Resp(200, body, {"Content-Type": mime})
    a = int(m.group(1))
    b = min(int(m.group(2)) if m.group(2) else len(body) - 1, len(body) - 1)
    return Resp(206, body[a:b + 1], {"Content-Type": mime, "Content-Range": f"bytes {a}-{b}/{len(body)}"})


class FakeSession:
    """Routes by URL without its query (and by the full URL first). A route is bytes, a dict (JSON), a Resp or a
    callable(url, headers) -> Resp."""

    def __init__(self, routes=None):
        self.routes = dict(routes or {})
        self.calls = []

    def get(self, url, headers=None, timeout=None, stream=False, allow_redirects=True):
        assert allow_redirects is False and stream is True and timeout
        self.calls.append((url, dict(headers or {})))
        route = self.routes.get(url, self.routes.get(url.split("?")[0]))
        if route is None:
            return Resp(404)
        if callable(route):
            return route(url, headers or {})
        if isinstance(route, Resp):
            return route
        if isinstance(route, (dict, list)):
            return Resp(200, json.dumps(route).encode(), {"Content-Type": "application/json"})
        return Resp(200, route)


class FakeHost:
    """The signed-session host's signed_json. `script` maps a path to a queue of answers (dict) or exceptions."""

    def __init__(self, script=None):
        self.script = {k: list(v) for k, v in (script or {}).items()}
        self.calls = []

    def signed_json(self, provider, method, path, *, body=None, query=None, headers=None, cancel=None,
                    deadline_s=30):
        self.calls.append({"provider": provider, "method": method, "path": path, "body": body,
                           "headers": dict(headers or {}), "deadline_s": deadline_s})
        queue = self.script.get(path) or []
        if not queue:
            raise AssertionError(f"unexpected signed call {path}")
        answer = queue.pop(0)
        if isinstance(answer, BaseException):
            raise answer
        return answer(body, headers) if callable(answer) else answer

    def connect(self, *a, **k):
        raise AssertionError("a source must never Connect by itself")

    complete = clear = connect

    def paths(self):
        return [c["path"] for c in self.calls]


def ticket():
    return {"ticket_id": TICKET, "expires_at": "2026-10-23T00:00:00Z"}


def api(path):
    return f"https://api.deezer.com/{path}"


def make(monkeypatch, tmp_path, *, script, cdn=None, meta=None, api_routes=None, limits=None):
    a = FakeSession({api(f"track/{DZ}"): meta or track_json(), **(api_routes or {})})
    c = FakeSession(cdn or {})
    host = FakeHost(script)
    store = audio.Store(base_dir=str(tmp_path))
    src = deezer.Deezer(host=host, store=store, session=a, cdn=c, limits=limits)
    monkeypatch.setattr(src, "enabled", lambda: True)
    src.fake_api, src.fake_cdn, src.fake_host, src.fake_store = a, c, host, store
    return src


def encrypted(root, **kw):
    return {"script": {"/tickets": [ticket()], "/dl/dzr": [descriptor()]},
            "cdn": {f"{CDN}/a.flac": root["patterned"]}, **kw}


def private_files(tmp_path):
    return [p for p in tmp_path.rglob("*") if p.is_file()]


# ---------- registration, gates, no I/O on import ----------

def test_off_unregistered_and_described_truthfully():
    src = deezer.SOURCE
    assert settings.SCHEMA[deezer.FLAG]["type"] == "bool" and settings.get(deezer.FLAG) is False and src.enabled() is False
    assert "dz" not in sources.SOURCES and [s for s in sources.ALL if s.key == "dz"] == [src]
    d = src.describe()
    assert d["key"] == "dz" and d["name"] == "Deezer" and d["can_keep"] is False and d["codec_label"] == "FLAC"
    assert d["requires_connection"] is True and d["playback"] == "direct" and d["catalog_only"] is False
    with pytest.raises(DeezerError) as e:
        src.search("anything", 5)
    assert e.value.reason == "off"
    with pytest.raises(DeezerError):
        src.resolve(DZ)


def test_import_and_construction_do_no_network_or_disk(tmp_path):
    code = (
        "import socket, os, sys, tempfile\n"
        "def no(*a, **k): raise SystemExit('network on import')\n"
        "socket.socket.connect = no\nsocket.create_connection = no\n"
        "before = set(os.listdir(tempfile.gettempdir()))\n"
        "import sources.deezer as d\n"
        "d.Deezer()\n"
        "after = set(os.listdir(tempfile.gettempdir()))\n"
        "assert not [n for n in after - before if n.startswith('reef-audio-')], after - before\n"
        "print('ok')\n")
    env = {**os.environ, "REEF_HISTORY_FILE": str(tmp_path / "h.json"), "REEF_TMP_DIR": str(tmp_path / "tmp"),
           "TMPDIR": str(tmp_path), "REEF_BROWSE_FILE": str(tmp_path / "b.json")}
    r = subprocess.run([sys.executable, "-c", code], cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)
    assert r.returncode == 0 and r.stdout.strip() == "ok", r.stderr


@pytest.mark.parametrize("bad", ["03135556", "0", "-1", "12a", "3135556\n", " 3135556", "١٢٣", "1" * 20, "deezer:1",
                                 "", None, 3135556])
def test_non_canonical_ids_are_refused_before_any_request(monkeypatch, tmp_path, bad):
    src = make(monkeypatch, tmp_path, script={})
    with pytest.raises(DeezerError) as e:
        src.resolve(bad)
    assert e.value.reason == "bad_id"
    assert src.fake_api.calls == [] and src.fake_host.calls == []
    assert src.info(bad) == {} and src.art(bad, 300) is None


# ---------- public metadata ----------

def test_search_uses_the_pinned_public_endpoint_and_shapes(monkeypatch, tmp_path):
    items = [track_json(), track_json(tid="3135557", title="Second", explicit_lyrics=True),
             {"id": 99, "type": "album", "title": "An album"}, {**track_json(), "id": "0099"}, {"id": 7, "title": "x"}]
    src = make(monkeypatch, tmp_path, script={}, api_routes={api("search"): {"data": items, "total": 5}})
    got = src.search("  pink   noise ", 3)
    assert [u for u, _ in src.fake_api.calls] == ["https://api.deezer.com/search?q=pink%20noise&limit=3"]
    assert set(src.fake_api.calls[0][1]) == {"User-Agent", "Accept"}
    assert [t["id"] for t in got] == ["dz:3135556", "dz:3135557"]
    t = got[0]
    assert (t["title"], t["channel"], t["album"], t["duration"], t["isrc"]) == (
        "Pink Noise Study", "Test Artist, Guest", "Studies", 5, "GBDUW0000059")
    assert t["art"] == COVER.replace("1000x1000", "1400x1400") and got[1]["explicit"] is True
    assert "preview" not in json.dumps(got) and "cdns-preview" not in json.dumps(got)
    src.search("pink noise", 3)  # remembered
    assert len(src.fake_api.calls) == 1


def test_info_and_art_cold_by_id_without_hint_fabrication(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    info = src.info(DZ, hint={"title": "Wrong", "artist": "Hint"})
    assert info == {"title": "Pink Noise Study", "artist": "Test Artist, Guest", "album": "Studies",
                    "art": COVER.replace("1000x1000", "1400x1400"), "duration": 5, "isrc": "GBDUW0000059"}
    assert src.art(DZ, 300) == ("redirect", COVER.replace("1000x1000", "1400x1400"))
    other = make(monkeypatch, tmp_path, script={}, meta=track_json(tid="3135557"))
    with pytest.raises(DeezerError) as e:
        other.track(DZ)
    assert e.value.reason == "other_id" and other.info(DZ, hint={"title": "T"}) == {}
    bad_art = make(monkeypatch, tmp_path, script={}, meta=track_json(album={"title": "A", "cover_xl":
                                                                            "https://evil.example/c.jpg"}))
    assert bad_art.art(DZ, 300) is None and bad_art.info(DZ)["art"] == ""


@pytest.mark.parametrize("answer, reason", [
    ({"error": {"type": "DataException", "message": "no data", "code": 800}}, "not_found"),
    ({"error": {"type": "Exception", "message": "Quota limit exceeded", "code": 4}}, "rate_limited"),
    ({"error": {"type": "OAuthException", "code": 300}}, "api_error"),
    (Resp(404), "not_found"), (Resp(429), "rate_limited"), (Resp(200, b"<html>hi</html>"), "malformed"),
    (Resp(302, headers={"Location": "https://evil.example/track/1"}), "redirect"),
    (Resp(200, b"x" * (2 * 1024 * 1024 + 1)), "size"),
    (Resp(200, (b"[" * 50) + (b"]" * 50)), "malformed"),          # nests deeper than any Deezer answer
    (track_json(duration=0), "malformed"), (track_json(type="episode"), "malformed"),
])
def test_metadata_errors_redirects_and_bodies_are_bounded_and_typed(monkeypatch, tmp_path, answer, reason):
    src = make(monkeypatch, tmp_path, script={}, meta=answer)
    with pytest.raises(DeezerError) as e:
        src.track(DZ)
    assert e.value.reason == reason and src.fake_host.calls == []
    assert "evil.example" not in [u.split("/")[2] for u, _ in src.fake_api.calls]


# ---------- the cipher: key, pattern, boundaries (oracle: LibreSSL, never this code) ----------

def test_key_is_the_pinned_derivation(root):
    v = root["vector"]
    assert hashlib.md5(DZ.encode()).hexdigest() == v["md5hex"]
    assert deezer.blowfish_key(DZ).hex() == v["key_hex"] and deezer.BLOWFISH_IV.hex() == v["iv_hex"]
    assert deezer.BLOWFISH_SECRET == b"g4el58wc0zvf9na1"


@pytest.mark.parametrize("read", [2048, 2048 * 3, 2048 * 5, 2048 * 3 * 128])
def test_patterned_decrypt_is_exact_across_read_sizes(monkeypatch, tmp_path, root, read):
    monkeypatch.setattr(deezer, "_READ", read)
    src = tmp_path / "enc.bin"
    src.write_bytes(root["patterned"])
    fd = os.open(tmp_path / "out.flac", os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        n = deezer.decrypt_patterned(str(src), fd, DZ, audio.Budget(30))
    finally:
        os.close(fd)
    out = (tmp_path / "out.flac").read_bytes()
    assert n == len(out) == root["vector"]["plain_bytes"]
    assert hashlib.sha256(out).hexdigest() == root["vector"]["plain_sha256"]
    tail = root["vector"]["partial_tail_bytes"]
    assert out[-tail:] == root["patterned"][-tail:]  # the partial final block is copied untouched
    for i in range(len(out) // 2048):  # only every third complete block changed
        same = out[i * 2048:(i + 1) * 2048] == root["patterned"][i * 2048:(i + 1) * 2048]
        assert same is (i not in root["vector"]["encrypted_block_indices"])


@needs_openssl
@pytest.mark.parametrize("size", [1, 2047, 2048, 2049, 4096, 6143, 6144, 6145, 3 * 2048 * 2 + 100])
def test_patterned_decrypt_stripe_and_tail_boundaries(tmp_path, root, size):
    plain = root["plain"][:size]
    (tmp_path / "enc").write_bytes(openssl_pattern(plain, root["vector"]["key_hex"]))
    fd = os.open(tmp_path / "out", os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        deezer.decrypt_patterned(str(tmp_path / "enc"), fd, DZ, audio.Budget(30))
    finally:
        os.close(fd)
    assert (tmp_path / "out").read_bytes() == plain


# ---------- the signed gateway ----------

@needs_ffmpeg
def test_ticket_and_download_requests_are_exactly_the_pinned_ones(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    src.resolve(DZ)
    t, dl = src.fake_host.calls
    assert (t["provider"], t["method"], t["path"]) == ("dz", "POST", "/tickets")
    assert t["body"] == {"capability": "download_ticket", "provider": "dzr", "resource_hash": hashlib.sha256(
        b"dzr:track:https://www.deezer.com/track/3135556").hexdigest()} and t["headers"] == {}
    assert (dl["provider"], dl["method"], dl["path"]) == ("dz", "POST", "/dl/dzr")
    assert dl["body"] == {"id": DZ, "type": "track", "platform": "deezer", "url": "https://www.deezer.com/track/3135556"}
    assert dl["headers"] == {"X-Zarz-Ticket": TICKET}
    # The CDN sees only a plain User-Agent: no ticket, no signature, no cookie.
    assert [(u, set(h)) for u, h in src.fake_cdn.calls] == [(f"{CDN}/a.flac?{TOKEN}", {"User-Agent"})]


@pytest.mark.parametrize("error, kind, reason", [
    (signed_session.ConnectionRequired("dz", "no session", reason="not_connected"), ConnectionNeeded, "not_connected"),
    (signed_session.VerificationRequired("dz", "verify", reason="verify"), VerificationNeeded, "verify"),
    (signed_session.Cancelled("dz", "cancelled"), DeezerError, "cancelled"),
    (signed_session.DeadlineExceeded("dz", "late"), DeezerError, "deadline"),
    (signed_session.Superseded("dz", "cleared", reason="cleared"), DeezerError, "superseded"),
    (signed_session.ProviderUnavailable("dz", "provider", status=503, contract=signed_session.ErrorContract(
        code="PROVIDER_UNAVAILABLE", origin="provider", retryable=True, retry_mode="same_operation"), retry_after=7),
     DeezerError, "provider_unavailable"),
    (signed_session.GatewayError("dz", "rate", status=429, contract=signed_session.ErrorContract(), retry_after=30),
     DeezerError, "rate_limited"),
])
def test_host_errors_stay_typed_and_never_connect(monkeypatch, tmp_path, error, kind, reason):
    src = make(monkeypatch, tmp_path, script={"/tickets": [error]})
    with pytest.raises(kind) as e:
        src.resolve(DZ)
    assert type(e.value) is kind and e.value.reason == reason
    assert src.fake_host.paths() == ["/tickets"] and src.fake_cdn.calls == []
    if reason == "provider_unavailable":
        assert e.value.status == 503 and e.value.retry_after == 7 and e.value.retry_mode == "same_operation"
    if reason == "rate_limited":
        assert e.value.status == 429 and e.value.retry_after == 30
    assert TICKET not in str(e.value) and "zarz" not in str(e.value).lower()


def test_missing_signed_helper_is_actionable_connect(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    src._host = None
    monkeypatch.setitem(sys.modules, "sources.signed_session", None)  # import fails
    monkeypatch.delattr(sources, "signed_session", raising=False)
    with pytest.raises(ConnectionNeeded) as e:
        src.resolve(DZ)
    assert e.value.reason == "helper_missing"


@needs_ffmpeg
def test_retryable_answers_take_a_new_ticket_or_poll_the_same_one(monkeypatch, tmp_path, root):
    monkeypatch.setattr(deezer, "_RETRY_SLEEP_MAX", 0.01)
    cdn = {f"{CDN}/a.flac": root["patterned"]}
    new_ticket = signed_session.GatewayError("dz", "busy", status=409, contract=signed_session.ErrorContract(
        code="TICKET_BUSY", retryable=True, retry_mode="new_ticket"))
    src = make(monkeypatch, tmp_path, cdn=cdn, script={"/tickets": [{"ticket_id": "t1"}, {"ticket_id": "t2"}],
                                                       "/dl/dzr": [new_ticket, descriptor()]})
    src.resolve(DZ)
    assert [c["headers"].get("X-Zarz-Ticket") for c in src.fake_host.calls if c["path"] == "/dl/dzr"] == ["t1", "t2"]
    poll = signed_session.GatewayError("dz", "pending", status=202, contract=signed_session.ErrorContract(
        code="PENDING", retryable=True, retry_mode="poll_existing"))
    src = make(monkeypatch, tmp_path, cdn=cdn, script={"/tickets": [{"ticket_id": "t1"}],
                                                       "/dl/dzr": [poll, descriptor()]})
    src.resolve(DZ)
    assert src.fake_host.paths() == ["/tickets", "/dl/dzr", "/dl/dzr"]
    gone = signed_session.GatewayError("dz", "gone", status=404, contract=signed_session.ErrorContract(
        code="TRACK_NOT_FOUND", retryable=True, retry_mode="new_ticket"))
    src = make(monkeypatch, tmp_path, cdn=cdn, script={"/tickets": [ticket()], "/dl/dzr": [gone]})
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ)
    assert e.value.reason == "not_found" and src.fake_host.paths() == ["/tickets", "/dl/dzr"]


# ---------- descriptor gates ----------

@pytest.mark.parametrize("answer, reason", [
    ({**descriptor(), "success": False}, "descriptor"),
    ({**descriptor(), "success": "true"}, "descriptor"),
    ({k: v for k, v in descriptor().items() if k != "success"}, "descriptor"),
    (descriptor(id=3135557), "other_id"),
    (descriptor(track_id="03135556"), "other_id"),
    (descriptor(is_preview=True), "preview"),
    (descriptor(deezer_format="MP3_320"), "not_flac"),
    (descriptor(requires_client_decryption=1), "descriptor"),          # parseBoolean reads only bools/"true"/"false"
    (descriptor(direct_downloadable="0"), "descriptor"),
    (descriptor(requires_client_decryption=True, deezer_encrypted=False), "descriptor"),   # contradicts itself
    (plain_descriptor(requires_client_decryption=None, deezer_encrypted=True), "descriptor"),
    (descriptor(download_url="http://e-cdns-proxy-a.dzcdn.net/x.flac"), "url"),
    (descriptor(download_url="https://user@e-cdns-proxy-a.dzcdn.net/x.flac"), "url"),
    (descriptor(download_url="https://dzcdn.net/x.flac"), "url"),
    (descriptor(download_url="https://e-cdns-proxy-a.dzcdn.net.evil.example/x.flac"), "url"),
    (descriptor(download_url="https://dl.musicdl.me/x.flac"), "url"),
    (descriptor(download_url="https://api.zarz.moe/v2/proxy/x.flac"), "url"),
    (descriptor(download_url=PREVIEW), "url"),                          # the 30 s clip's host, even on dzcdn.net
    (descriptor(download_url=""), "url"),
    ([descriptor()], "descriptor"),
])
def test_descriptor_gates(monkeypatch, tmp_path, answer, reason):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [answer]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(DZ)
    assert e.value.reason == reason and src.fake_cdn.calls == [] and private_files(tmp_path) == []


def test_descriptor_url_and_encryption_follow_the_pinned_precedence():
    p = deezer.parse_descriptor
    d = {"success": True, "direct_download_url": f"{CDN}/d.flac", "download_url": f"{CDN}/u.flac"}
    assert p({**d, "direct_downloadable": True}, DZ) == {"url": f"{CDN}/d.flac", "encrypted": False}
    assert p({**d, "direct_downloadable": "FALSE"}, DZ) == {"url": f"{CDN}/u.flac", "encrypted": True}
    assert p({**d}, DZ) == {"url": f"{CDN}/u.flac", "encrypted": False}            # nothing says encrypted
    assert p({**d, "deezer_encrypted": " true "}, DZ)["encrypted"] is True
    assert p({**d, "direct_downloadable": True, "requires_client_decryption": True}, DZ)["encrypted"] is True
    only_direct = {"success": True, "direct_download_url": f"{CDN}/d.flac", "direct_downloadable": False}
    assert p(only_direct, DZ) == {"url": f"{CDN}/d.flac", "encrypted": True}
    assert p({**d, "preview": PREVIEW}, DZ)["url"] == f"{CDN}/u.flac"            # a preview field is never read


# ---------- encrypted: the whole song, decrypted into its exact plaintext ----------

@needs_ffmpeg
def test_encrypted_song_becomes_the_exact_plaintext_flac(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    entry = src.resolve(DZ)
    path = entry["file"]
    data = Path(path).read_bytes()
    assert hashlib.sha256(data).hexdigest() == root["vector"]["plain_sha256"] == entry["sha256"]
    assert entry["bytes"] == len(data) == root["vector"]["plain_bytes"] and "url" not in entry
    assert (entry["protocol"], entry["mime"], entry["ext"], entry["codec"], entry["quality"]) == (
        "file", "audio/flac", "flac", "flac", "FLAC")
    assert (entry["bit_depth"], entry["sample_rate"], entry["channels"]) == (16, 44100, 2)
    assert abs(entry["duration"] - 5) < 0.01 and re.fullmatch(r"[0-9a-f]{16}", entry["materialized"]["id"])
    probe = json.loads(subprocess.run([FFPROBE, "-v", "error", "-show_entries", "stream=codec_name,sample_rate,"
                                       "channels,bits_per_raw_sample:format=duration,format_name", "-of", "json", path],
                                      check=True, capture_output=True).stdout)
    s = probe["streams"][0]
    assert (s["codec_name"], s["sample_rate"], s["channels"], s["bits_per_raw_sample"]) == ("flac", "44100", 2, "16")
    assert probe["format"]["format_name"] == "flac" and abs(float(probe["format"]["duration"]) - 5) < 0.01
    assert data[-281:] == root["patterned"][-281:]
    # Private: 0700 directory, 0600 file, a random name; the encrypted download and the decode check are gone.
    assert stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode) == 0o700
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    assert re.fullmatch(r"[0-9a-f]{32}\.flac", os.path.basename(path)) and DZ not in path
    assert private_files(tmp_path) == [Path(path)]
    assert src.usable(DZ, entry) and not src.usable("3135557", entry)
    assert not src.usable(DZ, {**entry, "materialized": {"id": "0" * 16}})
    src.forget(DZ)
    assert not os.path.exists(path) and not src.usable(DZ, entry)


@needs_ffmpeg
def test_materialized_file_serves_http_range_and_seeks(monkeypatch, tmp_path, root):
    """The contract the later streamer integration needs: send_file(entry["file"], conditional=True) answers 206."""
    from flask import Flask, send_file
    src = make(monkeypatch, tmp_path, **encrypted(root))
    entry = src.resolve(DZ)
    app = Flask("range-proof")

    @app.get("/s")
    def serve():
        return send_file(entry["file"], mimetype=entry["mime"], conditional=True, max_age=0)

    data = root["plain"]
    c = app.test_client()
    full = c.get("/s")
    assert full.status_code == 200 and full.data == data and full.headers["Accept-Ranges"] == "bytes"
    mid = len(data) // 2
    r = c.get("/s", headers={"Range": f"bytes={mid}-{mid + 9999}"})
    assert r.status_code == 206 and r.data == data[mid:mid + 10000]
    assert r.headers["Content-Range"] == f"bytes {mid}-{mid + 9999}/{len(data)}"
    tail = c.get("/s", headers={"Range": "bytes=-4096"})
    assert tail.status_code == 206 and tail.data == data[-4096:]
    assert c.get("/s", headers={"Range": f"bytes={len(data) + 10}-"}).status_code == 416
    served = tmp_path / "served.flac"
    served.write_bytes(full.data)
    out = subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-xerror", "-ss", "2.5", "-i", str(served),
                          "-f", "null", "-"], capture_output=True)
    assert out.returncode == 0
    assert pcm_sha(served) == pcm_sha(FIXTURE / "plain.flac")


@needs_ffmpeg
def test_a_dropped_connection_is_retried_from_an_empty_file(monkeypatch, tmp_path, root):
    answers = [Resp(200, root["patterned"], cut_at=128 * 1024), Resp(200, root["patterned"])]
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [descriptor()]},
               cdn={f"{CDN}/a.flac": lambda u, h: answers.pop(0)})
    entry = src.resolve(DZ)
    assert entry["sha256"] == root["vector"]["plain_sha256"] and len(src.fake_cdn.calls) == 2


@needs_ffmpeg
def test_a_cdn_body_without_content_length_is_read_whole_and_still_validated(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [descriptor()]},
               cdn={f"{CDN}/a.flac": Resp(200, root["patterned"], length=False)})
    assert src.resolve(DZ)["sha256"] == root["vector"]["plain_sha256"]


@needs_ffmpeg
@pytest.mark.parametrize("case, reason", [
    ("cut_mid_file_no_length", "not_flac"),      # STREAMINFO says 5 s, the bytes end at ~1 s: doesn't decode whole
    ("cut_short_of_its_length", "network"),      # Content-Length promises more than arrives (both tries)
    ("plain_marked_encrypted", "not_flac"),      # decrypting plaintext garbles it: never served as audio
    ("html", "not_flac"),
    ("other_tracks_key", "not_flac"),            # encrypted for another id: the right key doesn't open it
    ("one_second_song", "duration"),             # a real, whole 1 s FLAC is not this 5 s song
    ("redirect_off_cdn", "redirect"),
    ("expired", "expired"),
])
def test_encrypted_refusals_leave_no_file(monkeypatch, tmp_path, root, short, case, reason):
    body = {"cut_mid_file_no_length": Resp(200, root["patterned"][:80_000], length=False),
            "cut_short_of_its_length": Resp(200, root["patterned"][:80_000],
                                            {"Content-Length": str(len(root["patterned"]))}),
            "plain_marked_encrypted": root["plain"],
            "html": Resp(200, b"<html><body>Access denied</body></html>" * 100, {"Content-Type": "text/html"}),
            "other_tracks_key": openssl_pattern(root["plain"], deezer.blowfish_key("3135557").hex()),
            "one_second_song": short["patterned"],
            "redirect_off_cdn": Resp(302, headers={"Location": "https://evil.example/a.flac"}),
            "expired": Resp(403)}[case]
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [descriptor()]},
               cdn={f"{CDN}/a.flac": (lambda u, h: body) if isinstance(body, Resp) else body})
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ)
    assert e.value.reason == reason, (case, e.value.reason)
    assert private_files(tmp_path) == [] and src.fake_store.keys() == []
    assert "evil.example" not in [u.split("/")[2] for u, _ in src.fake_cdn.calls]


@needs_ffmpeg
def test_size_cap_refuses_rather_than_truncates(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root), limits=audio.Limits(max_total_bytes=100_000))
    with pytest.raises(StreamRefused) as e:
        src.resolve(DZ)
    assert e.value.reason == "size" and private_files(tmp_path) == []


def test_missing_cipher_and_missing_ffmpeg_are_actionable(monkeypatch, tmp_path, root):
    import builtins
    real = builtins.__import__

    def no_crypto(name, *a, **k):
        if name.startswith("Cryptodome"):
            raise ImportError(name)
        return real(name, *a, **k)
    src = make(monkeypatch, tmp_path, **encrypted(root))
    src._tools = {"ffmpeg": FFMPEG, "ffprobe": FFPROBE}
    monkeypatch.setattr(builtins, "__import__", no_crypto)
    with pytest.raises(DependencyMissing) as e:
        src.resolve(DZ)
    assert e.value.reason == "crypto_missing" and "pycryptodomex" in str(e.value)
    assert src.fake_cdn.calls == [] and private_files(tmp_path) == []
    monkeypatch.setattr(builtins, "__import__", real)
    src = make(monkeypatch, tmp_path, **encrypted(root))
    monkeypatch.setattr(audio, "TOOL_DIRS", ())
    monkeypatch.setattr(audio.shutil, "which", lambda name: None)
    monkeypatch.setattr(audio, "find_tool", lambda name, dirs=(): (_ for _ in ()).throw(
        audio.ToolMissing("Reef needs ffmpeg (FFmpeg) on the server to play this: install it")))
    with pytest.raises(DependencyMissing) as e:
        src.resolve(DZ)
    assert e.value.reason == "ffmpeg_missing" and "install" in str(e.value) and src.fake_cdn.calls == []


# ---------- unencrypted: a probed direct CDN URL ----------

@needs_ffmpeg
def test_unencrypted_full_song_is_probed_and_handed_on(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [plain_descriptor()]},
               cdn={f"{CDN}/p.flac": lambda u, h: ranged(root["plain"], h)})
    entry = src.resolve(DZ)
    assert entry["url"] == f"{CDN}/p.flac?{TOKEN}" and entry["protocol"] == "progressive" and "file" not in entry
    assert (entry["codec"], entry["bit_depth"], entry["sample_rate"], entry["channels"]) == ("flac", 16, 44100, 2)
    assert entry["headers"] == {"User-Agent": deezer.BROWSER_UA} and abs(entry["duration"] - 5) < 0.01
    (url, headers), = src.fake_cdn.calls
    assert headers["Range"] == "bytes=0-65535" and set(headers) == {"User-Agent", "Range"}
    assert private_files(tmp_path) == [] and src.usable(DZ, entry)
    assert not src.usable(DZ, {**entry, "url": PREVIEW}) and not src.usable(DZ, {**entry, "url": "https://x.example/"})


@needs_ffmpeg
@pytest.mark.parametrize("case, reason", [("html", "not_flac"), ("encrypted_bytes", "not_flac"),
                                          ("one_second_song", "duration"), ("part_without_size", "status")])
def test_unencrypted_refusals(monkeypatch, tmp_path, root, short, case, reason):
    body = {"html": b"<!doctype html><title>blocked</title>" * 50, "encrypted_bytes": root["patterned"],
            "one_second_song": short["plain"], "part_without_size": root["plain"]}[case]

    def answer(u, h):
        r = ranged(body, h)
        if case == "part_without_size":
            del r.headers["Content-Range"]
        return r
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [plain_descriptor()]},
               cdn={f"{CDN}/p.flac": answer})
    with pytest.raises(StreamRefused) as e:
        src.resolve(DZ)
    assert e.value.reason == reason


def test_full_length_tolerates_rounding_not_missing_audio():
    assert deezer.full_length(5.0, 5)[0] and deezer.full_length(4.6, 5)[0] and deezer.full_length(5.49, 5)[0]
    assert deezer.full_length(1.0, 5) == (False, "duration") and deezer.full_length(3.0, 5) == (False, "duration")
    assert deezer.full_length(30.0, 240) == (False, "preview") and deezer.full_length(236.0, 240)[0]
    assert deezer.full_length(None, 5) == (False, "duration")


# ---------- fences: clear / forget / cancel / off ----------

@needs_ffmpeg
def test_clear_during_the_final_cdn_chunk_keeps_nothing(monkeypatch, tmp_path, root):
    holder = {}

    def final(url, headers):
        def on_chunk(i, size, n):
            if i + size >= n:
                holder["src"].clear()
        return Resp(200, root["patterned"], on_chunk=on_chunk)
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [descriptor()]},
               cdn={f"{CDN}/a.flac": final})
    holder["src"] = src
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ)
    assert e.value.reason in ("superseded", "cancelled") and private_files(tmp_path) == []
    assert src.fake_store.keys() == []


@needs_ffmpeg
@pytest.mark.parametrize("target", ["decrypt_patterned", "run_tool", "probe", "sha256_file"])
def test_forget_after_each_step_cannot_publish_a_stale_file(monkeypatch, tmp_path, root, target):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    owner = deezer if target == "decrypt_patterned" else audio
    real = getattr(owner, target)

    def then_forget(*a, **k):
        out = real(*a, **k)
        src.forget(DZ)
        return out
    monkeypatch.setattr(owner, target, then_forget)
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ)
    assert e.value.reason == "superseded" and private_files(tmp_path) == [] and src.fake_store.keys() == []


@needs_ffmpeg
def test_switching_off_at_publish_deletes_the_finished_file(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    real = audio.sha256_file

    def then_off(*a, **k):
        out = real(*a, **k)
        monkeypatch.setattr(src, "enabled", lambda: False)
        return out
    monkeypatch.setattr(audio, "sha256_file", then_off)
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ)
    assert e.value.reason == "superseded" and private_files(tmp_path) == []


@needs_ffmpeg
def test_forget_racing_the_publish_itself_is_fenced_under_the_store_lock(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    real = src.fake_store.publish

    def forget_then_publish(key, path, fence):
        src.forget(DZ)
        return real(key, path, fence)
    monkeypatch.setattr(src.fake_store, "publish", forget_then_publish)
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ)
    assert e.value.reason == "superseded" and private_files(tmp_path) == []


@needs_ffmpeg
def test_caller_cancel_stops_the_download(monkeypatch, tmp_path, root):
    cancel = threading.Event()
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [descriptor()]},
               cdn={f"{CDN}/a.flac": lambda u, h: Resp(200, root["patterned"],
                                                       on_chunk=lambda i, s, n: i and cancel.set())})
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ, cancel=cancel)
    assert e.value.reason == "cancelled" and private_files(tmp_path) == []


def test_late_gateway_answer_after_clear_is_not_used(monkeypatch, tmp_path):
    holder = {}

    def late(body, headers):
        holder["src"].clear()
        return descriptor()
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [late]})
    holder["src"] = src
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ)
    assert e.value.reason == "superseded" and src.fake_cdn.calls == []


def test_resolve_fences_from_before_its_metadata_lookup(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    real = src.track

    def track_then_forget(native_id, fresh=False):
        meta = real(native_id, fresh)
        src.forget(native_id)  # lands between the metadata and the gateway
        return meta
    monkeypatch.setattr(src, "track", track_then_forget)
    with pytest.raises(DeezerError) as e:
        src.resolve(DZ)
    assert e.value.reason == "superseded" and src.fake_host.calls == []


def test_forget_and_clear_during_a_metadata_fetch_keep_nothing(monkeypatch, tmp_path):
    for action in ("forget", "clear"):
        src = make(monkeypatch, tmp_path, script={})

        def during(url, headers, src=src, action=action):
            src.forget(DZ) if action == "forget" else src.clear()
            return Resp(200, json.dumps(track_json()).encode())
        src.fake_api.routes[api(f"track/{DZ}")] = during
        with pytest.raises(DeezerError) as e:
            src.track(DZ)
        assert e.value.reason == "superseded" and src._meta == {}


def test_search_begun_before_a_forget_cannot_bring_the_forgotten_song_back(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})

    def search(url, headers):
        src.forget(DZ)
        return Resp(200, json.dumps({"data": [track_json(), track_json(tid="3135557")]}).encode())
    src.fake_api.routes[api("search")] = search
    assert [t["id"] for t in src.search("x", 5)] == ["dz:3135556", "dz:3135557"]
    assert DZ not in src._meta and "3135557" in src._meta and src._searches == {}


def test_off_is_checked_before_any_remembered_answer(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    src.track(DZ)
    monkeypatch.setattr(src, "enabled", lambda: False)
    with pytest.raises(DeezerError) as e:
        src.track(DZ)
    assert e.value.reason == "off" and src.info(DZ) == {} and src.art(DZ, 300) is None
    assert not src.usable(DZ, {"protocol": "progressive", "url": f"{CDN}/p.flac"})


@needs_ffmpeg
def test_clear_drops_live_files(monkeypatch, tmp_path, root):
    src = make(monkeypatch, tmp_path, **encrypted(root))
    entry = src.resolve(DZ)
    src.clear()
    assert not os.path.exists(entry["file"]) and not src.usable(DZ, entry) and src._meta == {}


def test_logs_and_errors_carry_no_url_ticket_or_key(monkeypatch, tmp_path, caplog):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/dzr": [
        descriptor(download_url=f"https://evil.example/x?{TOKEN}")]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(DZ)
    text = caplog.text + str(e.value)
    assert TOKEN not in text and TICKET not in text and "evil.example" not in text
    assert deezer.blowfish_key(DZ).hex() not in text
