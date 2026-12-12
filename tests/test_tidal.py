"""Tidal (sources/tidal.py), offline: a fake signed-session host stands in for api.zarz.moe/v2, a fake session answers
tidal.com/v1 and Tidal's CDN. The CDN serves real media made here by FFmpeg: a FLAC file for the BTS (direct) path and
an fMP4 FLAC DASH set (init + $Number$ segments, SegmentTimeline) for the materialized path, which must come out as
a real FLAC file whose decoded samples equal the segments' (PCM MD5), Range-servable by Flask's send_file. The JSON
shapes follow the tidal-web 1.2.9 extension's parsers (docs/sources/tidal.md); nothing reaches the network.
"""
import base64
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
from requests.structures import CaseInsensitiveDict

import settings
import sources
from sources import gateway_audio as audio
from sources import signed_session, tidal
from sources.tidal import ConnectionNeeded, DependencyMissing, StreamRefused, TidalError, VerificationNeeded

ROOT = Path(__file__).resolve().parent.parent
FFMPEG = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"
needs_ffmpeg = pytest.mark.skipif(not (os.path.exists(FFMPEG) and os.path.exists(FFPROBE)), reason="needs ffmpeg")

TID = "77646168"
COVER = "aa2b4c6e-1d3f-4a5b-9c7d-0e1f2a3b4c5d"
CDN = "https://sp-ad-fa.audio.tidal.com/mediatracks/CAEaKAgDEiQ"
TOKEN = "token=1792729337~c2VjcmV0LXNpZw"
TICKET = "tkt_9f8e7d6c5b4a"


def track_json(tid=TID, duration=12, title="Sine Study", **extra):
    return {"id": int(tid), "title": title, "version": None, "duration": duration, "isrc": "USUM71703861",
            "explicit": False, "audioQuality": "LOSSLESS", "trackNumber": 1, "volumeNumber": 1,
            "mediaMetadata": {"tags": ["LOSSLESS", "HIRES_LOSSLESS"]},
            "artists": [{"id": 1, "name": "Test Artist", "type": "MAIN"}, {"id": 2, "name": "Guest", "type": "FEATURED"}],
            "album": {"id": 77646164, "title": "Studies", "cover": COVER}, **extra}


# ---------- media made by FFmpeg ----------

def _ff(*args, cwd):
    subprocess.run([FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", *args], cwd=cwd, check=True)


@pytest.fixture(scope="session")
def media(tmp_path_factory):
    """{"flac16": bytes, "flac24": bytes, "preview": bytes, "dash16"/"dash24": {mpd, init, segs}}."""
    if not os.path.exists(FFMPEG):
        pytest.skip("needs ffmpeg")
    out = {}
    d = tmp_path_factory.mktemp("tidal-media")
    sine = "sine=frequency=440:sample_rate={rate}:duration={dur}"
    _ff("-f", "lavfi", "-i", sine.format(rate=44100, dur=12), "-ac", "2", "-c:a", "flac", "-sample_fmt", "s16",
        "f16.flac", cwd=d)
    _ff("-f", "lavfi", "-i", sine.format(rate=96000, dur=12), "-ac", "2", "-c:a", "flac", "-sample_fmt", "s32",
        "-bits_per_raw_sample", "24", "f24.flac", cwd=d)
    _ff("-f", "lavfi", "-i", sine.format(rate=44100, dur=30), "-ac", "2", "-c:a", "flac", "-sample_fmt", "s16",
        "preview.flac", cwd=d)
    out["flac16"], out["flac24"], out["preview"] = ((d / n).read_bytes() for n in ("f16.flac", "f24.flac",
                                                                                  "preview.flac"))
    for name, rate, fmt, extra in (("dash16", 44100, "s16", []), ("dash24", 96000, "s32",
                                                                   ["-bits_per_raw_sample", "24"])):
        sub = d / name
        sub.mkdir()
        _ff("-f", "lavfi", "-i", sine.format(rate=rate, dur=12), "-ac", "2", "-c:a", "flac", "-sample_fmt", fmt,
            *extra, "-f", "dash", "-seg_duration", "4", "-use_template", "1", "-use_timeline", "1",
            "-init_seg_name", "init.mp4", "-media_seg_name", "seg-$Number$.m4s", "out.mpd", cwd=sub)
        segs = sorted(sub.glob("seg-*.m4s"), key=lambda p: int(re.search(r"(\d+)", p.name).group(1)))
        out[name] = {"mpd": (sub / "out.mpd").read_text(), "init": (sub / "init.mp4").read_bytes(),
                     "segs": [p.read_bytes() for p in segs], "joined": sub / "joined.mp4"}
        out[name]["joined"].write_bytes(out[name]["init"] + b"".join(out[name]["segs"]))
    # A fragmented MP4 with an AAC track muxed before a FLAC one: fLaC/dfLa are present, but it isn't one FLAC track.
    _ff(*["-f", "lavfi", "-i", sine.format(rate=44100, dur=1)] * 2, "-map", "0:a", "-map", "1:a", "-c:a:0", "aac",
        "-c:a:1", "flac", "-strict", "-2", "-movflags", "empty_moov+frag_keyframe+default_base_moof", "-f", "mp4",
        "mixed.mp4", cwd=d)
    out["mixed"] = (d / "mixed.mp4").read_bytes()
    return out


def tidal_mpd(m, init_url=f"{CDN}/0.mp4?{TOKEN}", media_url=f"{CDN}/$Number$.mp4?{TOKEN}"):
    """FFmpeg's MPD as Tidal shapes it: absolute, signed CDN URLs (with &amp; as XML wants) for init and media."""
    text = m["mpd"].replace('initialization="init.mp4"', f'initialization="{init_url}"')
    return text.replace('media="seg-$Number$.m4s"', f'media="{media_url}"')


def pcm_md5(path):
    out = subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-i", f"file:{path}", "-map", "0:a:0", "-f",
                          "md5", "-"], check=True, capture_output=True).stdout
    return out.decode().strip()


def b64(text):
    return base64.b64encode(text.encode()).decode()


def dl_answer(manifest, mime="application/dash+xml", quality="LOSSLESS", bits=16, rate=44100, **data):
    return {"data": {"trackId": int(TID), "assetPresentation": "FULL", "audioMode": "STEREO",
                     "audioQuality": quality, "manifestMimeType": mime, "manifestHash": "h", "manifest": b64(manifest),
                     "bitDepth": bits, "sampleRate": rate, **data}}


def bts(url=f"{CDN}/0.flac?{TOKEN}", **extra):
    return json.dumps({"mimeType": "audio/flac", "codecs": "flac", "encryptionType": "NONE", "urls": [url], **extra})


# ---------- fakes ----------

class Resp:
    def __init__(self, status=200, body=b"", headers=None, on_chunk=None):
        self.status_code = status
        self.headers = CaseInsensitiveDict(headers or {})
        if body and "Content-Length" not in self.headers and status in (200, 206):
            self.headers["Content-Length"] = str(len(body))
        self._body = body
        self._on_chunk = on_chunk

    def iter_content(self, size):
        for i in range(0, len(self._body), size):
            if self._on_chunk:
                self._on_chunk(i, size, len(self._body))
            yield self._body[i:i + size]

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def ranged(body, headers):
    m = re.fullmatch(r"bytes=(\d+)-(\d*)", headers.get("Range", "") or "")
    if not m:
        return Resp(200, body, {"Content-Type": "audio/flac"})
    a = int(m.group(1))
    b = min(int(m.group(2)) if m.group(2) else len(body) - 1, len(body) - 1)
    return Resp(206, body[a:b + 1], {"Content-Type": "audio/flac", "Content-Range": f"bytes {a}-{b}/{len(body)}"})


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


def api_url(path):
    return f"https://tidal.com/v1/{path}"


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


def make(monkeypatch, tmp_path, *, script, routes=None, quality="LOSSLESS", track=None, limits=None, tools=None):
    meta = Resp(200, json.dumps(track or track_json()).encode())
    api = FakeSession({api_url(f"tracks/{TID}"): meta, **(routes or {}).get("api", {})})
    cdn = FakeSession((routes or {}).get("cdn", {}))
    host = FakeHost(script)
    store = audio.Store(base_dir=str(tmp_path))
    src = tidal.Tidal(host=host, store=store, session=api, cdn=cdn, quality=quality, limits=limits, tools=tools)
    monkeypatch.setattr(src, "enabled", lambda: True)
    src.fake_api, src.fake_cdn, src.fake_host, src.fake_store = api, cdn, host, store
    return src


def dash_routes(m):
    cdn = {f"{CDN}/0.mp4": m["init"]}
    for i, seg in enumerate(m["segs"], 1):
        cdn[f"{CDN}/{i}.mp4"] = seg
    return {"cdn": cdn}


def private_files(tmp_path):
    return [p for p in tmp_path.rglob("*") if p.is_file()]


# ---------- registration, gates, no I/O on import ----------

def test_off_unregistered_and_described_truthfully():
    src = tidal.SOURCE
    assert settings.SCHEMA[tidal.FLAG]["type"] == "bool" and settings.get(tidal.FLAG) is False and src.enabled() is False
    assert "td" not in sources.SOURCES and [s for s in sources.ALL if s.key == "td"] == [src]
    d = src.describe()
    assert d["key"] == "td" and d["name"] == "Tidal" and d["can_keep"] is False
    assert d["requires_connection"] is True and d["playback"] == "direct" and d["catalog_only"] is False
    with pytest.raises(TidalError) as e:
        src.search("anything", 5)
    assert e.value.reason == "off"
    with pytest.raises(TidalError):
        src.resolve(TID)


def test_import_and_construction_do_no_network_or_disk(tmp_path):
    code = (
        "import socket, os, sys, tempfile\n"
        "def no(*a, **k): raise SystemExit('network on import')\n"
        "socket.socket.connect = no\nsocket.create_connection = no\n"
        "before = set(os.listdir(tempfile.gettempdir()))\n"
        "import sources.tidal as t, sources.gateway_audio as g\n"
        "t.Tidal(); g.Store()\n"
        "after = set(os.listdir(tempfile.gettempdir()))\n"
        "assert not [n for n in after - before if n.startswith('reef-audio-')], after - before\n"
        "print('ok')\n")
    env = {**os.environ, "REEF_HISTORY_FILE": str(tmp_path / "h.json"), "REEF_TMP_DIR": str(tmp_path / "tmp"),
           "TMPDIR": str(tmp_path), "REEF_BROWSE_FILE": str(tmp_path / "b.json")}
    r = subprocess.run([sys.executable, "-c", code], cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)
    assert r.returncode == 0 and r.stdout.strip() == "ok", r.stderr


@pytest.mark.parametrize("bad", ["0123", "0", "-1", "12a", "123\n", "١٢٣", "1" * 20, "", None, 123])
def test_non_canonical_ids_are_refused_before_any_request(monkeypatch, tmp_path, bad):
    src = make(monkeypatch, tmp_path, script={})
    with pytest.raises(TidalError) as e:
        src.resolve(bad)
    assert e.value.reason == "bad_id"
    assert src.fake_api.calls == [] and src.fake_host.calls == []
    assert src.info(bad) == {} and src.art(bad, 300) is None


# ---------- public metadata ----------

def test_search_uses_the_pinned_public_endpoint_and_shapes(monkeypatch, tmp_path):
    items = [track_json(), track_json(tid="1", title="Other", version="Live", duration=200),
             {"id": True, "title": "bool id", "duration": 10}, {"id": 5, "title": "neg", "duration": -3},
             {"id": 6, "title": "huge", "duration": 10 ** 400}, {"id": 7, "title": "", "duration": 10},
             {"id": 10 ** 30, "title": "huge id", "duration": 10}, "x"]
    body = json.dumps({"limit": 5, "offset": 0, "totalNumberOfItems": 8, "items": items}).encode()
    search = Resp(200, body)
    src = make(monkeypatch, tmp_path, script={}, routes={"api": {api_url("search/tracks"): search}})
    out = src.search("  sine   study ", 5)
    assert [t["id"] for t in out] == ["td:77646168", "td:1"]
    first = out[0]
    assert first == {"id": "td:77646168", "title": "Sine Study", "channel": "Test Artist, Guest", "duration": 12,
                     "source": "td", "thumb": f"https://resources.tidal.com/images/{COVER.replace('-', '/')}/1280x1280.jpg",
                     "art": f"https://resources.tidal.com/images/{COVER.replace('-', '/')}/1280x1280.jpg",
                     "album": "Studies", "isrc": "USUM71703861", "quality": "24bit"}
    assert out[1]["title"] == "Other (Live)"
    url, headers = src.fake_api.calls[0]
    assert url == ("https://tidal.com/v1/search/tracks?countryCode=US&locale=en_US&deviceType=BROWSER"
                   "&query=sine%20study&limit=5&offset=0")
    assert headers["x-tidal-token"] == tidal.PUBLIC_TOKEN and headers["Accept"] == "application/json"
    assert not any(k.lower().startswith("x-zarz") for k in headers)
    src.search("sine study", 5)
    assert len(src.fake_api.calls) == 1  # remembered for SEARCH_TTL
    assert src.fake_host.calls == []     # metadata never touches the signed gateway
    src.fake_api.routes[api_url("search/tracks")] = Resp(200, b'{"items": [{"id": 1, "duration": NaN}]}')
    with pytest.raises(TidalError) as e:
        src.search("other", 5)
    assert e.value.reason == "malformed"


def test_info_and_art_cold_by_id_without_hint_fabrication(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    assert src.info(TID, hint={"title": "Made Up", "artist": "Nobody"}) == {
        "title": "Sine Study", "artist": "Test Artist, Guest", "album": "Studies",
        "art": f"https://resources.tidal.com/images/{COVER.replace('-', '/')}/1280x1280.jpg", "duration": 12,
        "isrc": "USUM71703861"}
    assert src.art(TID, 64) == ("redirect", f"https://resources.tidal.com/images/{COVER.replace('-', '/')}/1280x1280.jpg")
    other = make(monkeypatch, tmp_path, script={}, track=track_json(album={"title": "x", "cover": "../../evil"}))
    assert other.art(TID, 300) is None and other.info(TID)["art"] == ""


def test_metadata_redirects_bodies_and_errors_are_bounded(monkeypatch, tmp_path):
    off_host = Resp(302, b"", {"Location": "https://evil.example/v1/tracks/1"})
    src = make(monkeypatch, tmp_path, script={})
    src.fake_api.routes[api_url(f"tracks/{TID}")] = off_host
    with pytest.raises(TidalError) as e:
        src.track(TID)
    assert e.value.reason == "redirect" and len(src.fake_api.calls) == 1
    src.fake_api.routes[api_url(f"tracks/{TID}")] = Resp(200, b"{" + b" " * (3 * 1024 * 1024) + b"}")
    with pytest.raises(TidalError) as e:
        src.track(TID)
    assert e.value.reason == "size"
    src.fake_api.routes[api_url(f"tracks/{TID}")] = Resp(200, json.dumps(track_json(tid="1")).encode())
    with pytest.raises(TidalError) as e:
        src.track(TID)
    assert e.value.reason == "malformed"
    src.fake_api.routes[api_url(f"tracks/{TID}")] = Resp(404)
    with pytest.raises(TidalError) as e:
        src.track(TID)
    assert e.value.reason == "not_found"


# ---------- signed requests: exact routes, no Connect ----------

@needs_ffmpeg
def test_ticket_and_download_requests_are_exactly_the_pinned_ones(monkeypatch, tmp_path, media):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/tid": [dl_answer(bts(), mime="application/vnd.tidal.bts")]},
               routes={"cdn": {f"{CDN}/0.flac": lambda u, h: ranged(media["flac16"], h)}})
    src.resolve(TID)
    t, d = src.fake_host.calls
    assert (t["provider"], t["method"], t["path"]) == ("td", "POST", "/tickets")
    assert t["body"] == {"capability": "download_ticket", "provider": "tid",
                         "resource_hash": hashlib.sha256(b"tid:track:77646168").hexdigest()}
    assert t["headers"] == {}
    assert (d["provider"], d["method"], d["path"]) == ("td", "POST", "/dl/tid")
    assert d["body"] == {"id": TID, "quality": "LOSSLESS"} and d["headers"] == {"X-Zarz-Ticket": TICKET}
    assert 0 < d["deadline_s"] <= 300
    for _, headers in src.fake_cdn.calls:  # the CDN never sees a gateway header or the ticket
        assert set(headers) <= {"User-Agent", "Range"}


@pytest.mark.parametrize("error, kind, reason", [
    (signed_session.ConnectionRequired("td", "no session", reason="not_connected"), ConnectionNeeded, "not_connected"),
    (signed_session.VerificationRequired("td", "verify", reason="verify"), VerificationNeeded, "verify"),
    (signed_session.Cancelled("td", "cancelled"), TidalError, "cancelled"),
    (signed_session.DeadlineExceeded("td", "late"), TidalError, "deadline"),
    (signed_session.Superseded("td", "cleared", reason="cleared"), TidalError, "superseded"),
    (signed_session.ProviderUnavailable("td", "provider", status=503, contract=signed_session.ErrorContract(
        code="PROVIDER_UNAVAILABLE", origin="provider", retryable=True, retry_mode="same_operation"), retry_after=7),
     TidalError, "provider_unavailable"),
    (signed_session.GatewayError("td", "rate", status=429, contract=signed_session.ErrorContract(), retry_after=30),
     TidalError, "rate_limited"),
])
def test_host_errors_stay_typed_and_never_connect(monkeypatch, tmp_path, error, kind, reason):
    src = make(monkeypatch, tmp_path, script={"/tickets": [error]})
    with pytest.raises(kind) as e:
        src.resolve(TID)
    assert type(e.value) is kind and e.value.reason == reason
    assert src.fake_host.paths() == ["/tickets"]  # no retry with another ticket, no /dl/tid, no Connect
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
        src.resolve(TID)
    assert e.value.reason == "helper_missing"


@needs_ffmpeg
def test_retryable_answers_take_a_new_ticket_or_poll_the_same_one(monkeypatch, tmp_path, media):
    monkeypatch.setattr(tidal, "_RETRY_SLEEP_MAX", 0.01)
    flac = {"cdn": {f"{CDN}/0.flac": lambda u, h: ranged(media["flac16"], h)}}
    new_ticket = signed_session.GatewayError("td", "busy", status=409, contract=signed_session.ErrorContract(
        code="TICKET_BUSY", retryable=True, retry_mode="new_ticket"))
    src = make(monkeypatch, tmp_path, routes=flac, script={
        "/tickets": [{"ticket_id": "t1"}, {"ticket_id": "t2"}],
        "/dl/tid": [new_ticket, dl_answer(bts(), mime="application/vnd.tidal.bts")]})
    src.resolve(TID)
    assert [c["headers"].get("X-Zarz-Ticket") for c in src.fake_host.calls if c["path"] == "/dl/tid"] == ["t1", "t2"]
    poll = signed_session.GatewayError("td", "pending", status=202, contract=signed_session.ErrorContract(
        code="PENDING", retryable=True, retry_mode="poll_existing"))
    src = make(monkeypatch, tmp_path, routes=flac, script={
        "/tickets": [{"ticket_id": "t1"}], "/dl/tid": [poll, dl_answer(bts(), mime="application/vnd.tidal.bts")]})
    src.resolve(TID)
    assert src.fake_host.paths() == ["/tickets", "/dl/tid", "/dl/tid"]
    assert [c["headers"]["X-Zarz-Ticket"] for c in src.fake_host.calls[1:]] == ["t1", "t1"]
    stop = signed_session.GatewayError("td", "denied", status=403, contract=signed_session.ErrorContract(
        code="TICKET_INVALID", retryable=False, retry_mode="none"))
    src = make(monkeypatch, tmp_path, routes=flac, script={"/tickets": [ticket()], "/dl/tid": [stop]})
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason == "ticket_invalid" and src.fake_host.paths() == ["/tickets", "/dl/tid"]


# ---------- direct BTS FLAC ----------

@needs_ffmpeg
def test_direct_bts_flac_full_song_is_probed_and_handed_on(monkeypatch, tmp_path, media):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/tid": [dl_answer(bts(), mime="application/vnd.tidal.bts")]},
               routes={"cdn": {f"{CDN}/0.flac": lambda u, h: ranged(media["flac16"], h)}})
    entry = src.resolve(TID)
    assert entry["url"] == f"{CDN}/0.flac?{TOKEN}" and entry["protocol"] == "progressive"
    assert entry["mime"] == "audio/flac" and entry["ext"] == "flac" and entry["codec"] == "flac"
    assert (entry["bit_depth"], entry["sample_rate"]) == (16, 44100) and abs(entry["duration"] - 12) < 0.01
    assert entry["headers"] == {"User-Agent": tidal.BROWSER_UA} and entry["quality"] == "LOSSLESS"
    (url, headers), = src.fake_cdn.calls
    assert headers["Range"] == f"bytes=0-{tidal._PROBE_BYTES - 1}"
    assert src.usable(TID, entry) and not src.usable(TID, {**entry, "url": "https://evil.example/x.flac"})
    assert private_files(tmp_path) == []  # nothing materialized for a direct file


@needs_ffmpeg
@pytest.mark.parametrize("case, reason", [
    ("preview", "preview"), ("hires_for_lossless", "quality"), ("not_flac", "not_flac"), ("claim_mismatch", "quality"),
    ("asset_preview", "preview"), ("encrypted", "encrypted"), ("mp4_mime", "not_flac"), ("off_host", "url"),
    ("userinfo", "url"), ("port", "url"), ("http", "url"), ("redirect_off", "redirect"), ("expired", "expired"),
    ("spatial", "unsupported_quality"), ("other_track", "descriptor"), ("bad_b64", "manifest")])
def test_direct_refusals(monkeypatch, tmp_path, media, case, reason):
    body, answer = media["flac16"], dl_answer(bts(), mime="application/vnd.tidal.bts")
    url = f"{CDN}/0.flac"
    track = None
    if case == "preview":
        body, track = media["preview"], track_json(duration=200)
    elif case == "hires_for_lossless":
        body = media["flac24"]
        answer = dl_answer(bts(), mime="application/vnd.tidal.bts", bits=None, rate=None, audioQuality="LOSSLESS")
    elif case == "not_flac":
        body = b"<html>not audio</html>" * 10
    elif case == "claim_mismatch":
        answer = dl_answer(bts(), mime="application/vnd.tidal.bts", rate=48000)
    elif case == "asset_preview":
        answer["data"]["assetPresentation"] = "PREVIEW"
    elif case == "encrypted":
        answer = dl_answer(bts(encryptionType="OLD_AES", keyId="k"), mime="application/vnd.tidal.bts")
    elif case == "mp4_mime":
        answer = dl_answer(bts(mimeType="audio/mp4", codecs="mp4a.40.2"), mime="application/vnd.tidal.bts")
    elif case in ("off_host", "userinfo", "port", "http"):
        bad = {"off_host": "https://audio.tidal.com.evil.example/0.flac", "userinfo": f"https://u:p@{CDN[8:]}/0.flac",
               "port": CDN.replace(".com/", ".com:8443/") + "/0.flac", "http": CDN.replace("https", "http") + "/0.flac"}
        answer = dl_answer(bts(url=bad[case]), mime="application/vnd.tidal.bts")
    elif case == "redirect_off":
        body = Resp(302, b"", {"Location": "https://evil.example/0.flac"})
    elif case == "expired":
        body = Resp(403)
    elif case == "spatial":
        answer["data"]["audioMode"] = "DOLBY_ATMOS"
    elif case == "other_track":
        answer["data"]["trackId"] = 1
    elif case == "bad_b64":
        answer["data"]["manifest"] = "!!!not base64"
    route = body if isinstance(body, Resp) else (lambda u, h, b=body: ranged(b, h))
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/tid": [answer]},
               routes={"cdn": {url: route}}, track=track)
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason == reason, (case, e.value, e.value.reason)
    assert src.fake_host.paths() == ["/tickets", "/dl/tid"]  # no lower tier, no second try
    assert TOKEN not in str(e.value) and TICKET not in str(e.value)
    if case in ("off_host", "userinfo", "port", "http"):
        assert src.fake_cdn.calls == []  # refused before any request
    if case == "redirect_off":
        assert [u for u, _ in src.fake_cdn.calls] == [f"{CDN}/0.flac?{TOKEN}"]


def test_unsupported_qualities_are_refused_truthfully(monkeypatch, tmp_path):
    for quality in ("HIGH", "LOW", "DOLBY_ATMOS", "MP3"):
        src = make(monkeypatch, tmp_path, script={}, quality=quality)
        with pytest.raises(StreamRefused) as e:
            src.resolve(TID)
        assert e.value.reason == "unsupported_quality" and src.fake_host.calls == [] and src.fake_api.calls == []


@needs_ffmpeg
def test_hi_res_falls_back_only_when_the_gateway_confirms_it(monkeypatch, tmp_path, media):
    flac = {"cdn": {f"{CDN}/0.flac": lambda u, h: ranged(media["flac16"], h)}}
    lower = dl_answer(bts(), mime="application/vnd.tidal.bts", quality="LOSSLESS", bits=16)
    src = make(monkeypatch, tmp_path, quality="HI_RES_LOSSLESS", routes=flac, script={
        "/tickets": [{"ticket_id": "t1"}, {"ticket_id": "t2"}], "/dl/tid": [lower, lower]})
    entry = src.resolve(TID)
    assert [c["body"].get("quality") for c in src.fake_host.calls if c["path"] == "/dl/tid"] == \
        ["HI_RES_LOSSLESS", "LOSSLESS"]
    assert entry["quality"] == "LOSSLESS" and entry["bit_depth"] == 16
    unconfirmed = signed_session.NetworkError("td", "down")
    src = make(monkeypatch, tmp_path, quality="HI_RES_LOSSLESS", routes=flac, script={
        "/tickets": [ticket()], "/dl/tid": [unconfirmed]})
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason == "network_error" and src.fake_host.paths() == ["/tickets", "/dl/tid"]
    hires_claim_16bit_file = dl_answer(bts(), mime="application/vnd.tidal.bts", quality="HI_RES_LOSSLESS", bits=24,
                                       rate=44100)
    src = make(monkeypatch, tmp_path, quality="HI_RES_LOSSLESS", routes=flac, script={
        "/tickets": [ticket()], "/dl/tid": [hires_claim_16bit_file]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "quality"  # the probed file, not the claim, decides; no silent 16-bit


# ---------- DASH, materialized into a real FLAC ----------

@needs_ffmpeg
def test_dash_lossless_is_materialized_into_real_full_flac(monkeypatch, tmp_path, media):
    m = media["dash16"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), script={
        "/tickets": [ticket()], "/dl/tid": [dl_answer(tidal_mpd(m))]})
    entry = src.resolve(TID)
    path = entry["file"]
    assert os.path.isabs(path) and entry["protocol"] == "file" and "url" not in entry
    assert (entry["mime"], entry["ext"], entry["codec"], entry["quality"]) == ("audio/flac", "flac", "flac", "LOSSLESS")
    assert (entry["bit_depth"], entry["sample_rate"]) == (16, 44100) and abs(entry["duration"] - 12) < 0.05
    data = Path(path).read_bytes()
    assert data[:4] == b"fLaC" and entry["bytes"] == len(data) and entry["sha256"] == hashlib.sha256(data).hexdigest()
    probe = json.loads(subprocess.run([FFPROBE, "-v", "error", "-show_entries",
                                       "stream=codec_name,sample_rate,bits_per_raw_sample:format=duration,format_name",
                                       "-of", "json", path], check=True, capture_output=True).stdout)
    assert probe["streams"][0]["codec_name"] == "flac" and probe["format"]["format_name"] == "flac"
    assert probe["streams"][0]["bits_per_raw_sample"] == "16" and abs(float(probe["format"]["duration"]) - 12) < 0.05
    assert pcm_md5(path) == pcm_md5(m["joined"])  # lossless: the decoded samples are the segments' samples
    # Private: 0700 directory, 0600 file, a random name with nothing from the id, URL or token in it.
    assert stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode) == 0o700
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    assert re.fullmatch(r"[0-9a-f]{32}\.flac", os.path.basename(path))
    assert private_files(tmp_path) == [Path(path)]  # the joined fMP4 is gone
    urls = [u for u, _ in src.fake_cdn.calls]
    assert urls == [f"{CDN}/0.mp4?{TOKEN}"] + [f"{CDN}/{i}.mp4?{TOKEN}" for i in range(1, len(m["segs"]) + 1)]
    assert all(set(h) == {"User-Agent"} for _, h in src.fake_cdn.calls)
    assert src.usable(TID, entry)
    src.forget(TID)
    assert not os.path.exists(path) and not src.usable(TID, entry)


@needs_ffmpeg
def test_materialized_file_serves_http_range_through_flask_send_file(monkeypatch, tmp_path, media):
    """The contract the later streamer integration needs: send_file(entry["file"], conditional=True) answers 206."""
    from flask import Flask, send_file
    m = media["dash16"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), script={
        "/tickets": [ticket()], "/dl/tid": [dl_answer(tidal_mpd(m))]})
    entry = src.resolve(TID)
    app = Flask("range-proof")

    @app.get("/s")
    def serve():
        return send_file(entry["file"], mimetype=entry["mime"], conditional=True, max_age=0)

    data = Path(entry["file"]).read_bytes()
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
    # A seek decodes from the middle: FFmpeg reads the served bytes from 6 s on.
    served = tmp_path / "served.flac"
    served.write_bytes(full.data)
    out = subprocess.run([FFMPEG, "-nostdin", "-loglevel", "error", "-ss", "6", "-i", str(served), "-f", "null", "-"],
                         capture_output=True)
    assert out.returncode == 0


@needs_ffmpeg
def test_dash_hi_res_stays_24_bit(monkeypatch, tmp_path, media):
    m = media["dash24"]
    src = make(monkeypatch, tmp_path, quality="HI_RES_LOSSLESS", routes=dash_routes(m), script={
        "/tickets": [ticket()], "/dl/tid": [dl_answer(tidal_mpd(m), quality="HI_RES_LOSSLESS", bits=24, rate=96000)]})
    entry = src.resolve(TID)
    assert (entry["bit_depth"], entry["sample_rate"], entry["quality"]) == (24, 96000, "HI_RES_LOSSLESS")
    assert pcm_md5(entry["file"]) == pcm_md5(m["joined"])
    src = make(monkeypatch, tmp_path / "b", quality="LOSSLESS", routes=dash_routes(m), script={
        "/tickets": [ticket()], "/dl/tid": [dl_answer(tidal_mpd(m), quality="LOSSLESS", bits=None, rate=None)]})
    (tmp_path / "b").mkdir(exist_ok=True)
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "quality"  # 24-bit audio is never handed on as LOSSLESS (CD)
    assert private_files(tmp_path / "b") == []


@needs_ffmpeg
def test_dash_cdn_failures_leave_no_file(monkeypatch, tmp_path, media):
    m = media["dash16"]
    for status, reason in ((403, "expired"), (404, "missing"), (410, "missing")):
        routes = dash_routes(m)
        routes["cdn"][f"{CDN}/2.mp4"] = Resp(status)
        src = make(monkeypatch, tmp_path, routes=routes, script={"/tickets": [ticket()],
                                                                  "/dl/tid": [dl_answer(tidal_mpd(m))]})
        with pytest.raises(TidalError) as e:
            src.resolve(TID)
        assert e.value.reason == reason and private_files(tmp_path) == [] and src.fake_store.keys() == []
    routes = dash_routes(m)
    routes["cdn"][f"{CDN}/1.mp4"] = Resp(302, b"", {"Location": "https://evil.example/1.mp4"})
    src = make(monkeypatch, tmp_path, routes=routes, script={"/tickets": [ticket()],
                                                              "/dl/tid": [dl_answer(tidal_mpd(m))]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "redirect" and private_files(tmp_path) == []
    assert not any("evil.example" in u for u, _ in src.fake_cdn.calls)


@needs_ffmpeg
def test_dash_encrypted_or_foreign_media_is_refused_before_ffmpeg(monkeypatch, tmp_path, media):
    m = media["dash16"]
    ran = []
    real = audio.run_tool
    monkeypatch.setattr(audio, "run_tool", lambda *a, **k: ran.append(a) or real(*a, **k))
    for name, patch in (("tenc", lambda d: d["init"].replace(b"dfLa", b"tenc")),
                        ("pssh", lambda d: d["init"] + b"\x00\x00\x00\x08pssh"),
                        ("aac", lambda d: d["init"].replace(b"fLaC", b"mp4a").replace(b"dfLa", b"esds")),
                        ("aac+flac", lambda d: media["mixed"])):
        routes = dash_routes(m)
        routes["cdn"][f"{CDN}/0.mp4"] = patch(m)
        src = make(monkeypatch, tmp_path, routes=routes, script={"/tickets": [ticket()],
                                                                  "/dl/tid": [dl_answer(tidal_mpd(m))]})
        with pytest.raises(StreamRefused) as e:
            src.resolve(TID)
        assert e.value.reason == ("format" if name.startswith("aac") else "encrypted"), name
        assert private_files(tmp_path) == []
    routes = dash_routes(m)
    routes["cdn"][f"{CDN}/2.mp4"] = m["segs"][1].replace(b"moof", b"moov", 1)
    src = make(monkeypatch, tmp_path, routes=routes, script={"/tickets": [ticket()],
                                                              "/dl/tid": [dl_answer(tidal_mpd(m))]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "format" and ran == [] and private_files(tmp_path) == []


@needs_ffmpeg
def test_dash_size_and_output_caps_refuse_rather_than_truncate(monkeypatch, tmp_path, media):
    m = media["dash16"]
    total = len(m["init"]) + sum(map(len, m["segs"]))
    for limits, reason in ((audio.Limits(max_total_bytes=total - 1), "size"),
                           (audio.Limits(max_segment_bytes=max(map(len, m["segs"])) - 1), "size"),
                           (audio.Limits(max_output_bytes=20_000), "size"),
                           (audio.Limits(max_segments=2), "segments")):
        src = make(monkeypatch, tmp_path, routes=dash_routes(m), limits=limits,
                   script={"/tickets": [ticket()], "/dl/tid": [dl_answer(tidal_mpd(m))]})
        with pytest.raises(StreamRefused) as e:
            src.resolve(TID)
        assert e.value.reason == reason, limits
        assert private_files(tmp_path) == [] and src.fake_store.keys() == []


@needs_ffmpeg
def test_dash_duration_must_be_the_song(monkeypatch, tmp_path, media):
    m = media["dash16"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), track=track_json(duration=200),
               script={"/tickets": [ticket()], "/dl/tid": [dl_answer(tidal_mpd(m))]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "preview" and src.fake_cdn.calls == []  # refused from the timeline, nothing fetched
    # A timeline (and song) of 20 s whose segments hold 12 s: refused after conversion, nothing kept.
    longer = m["mpd"].replace('d="179712"', 'd="300000"').replace('d="173664"', 'd="282000"')
    longer = longer.replace('mediaPresentationDuration="PT12.0S"', 'mediaPresentationDuration="PT20.0S"')
    assert longer != m["mpd"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), track=track_json(duration=20),
               script={"/tickets": [ticket()], "/dl/tid": [dl_answer(tidal_mpd({**m, "mpd": longer}))]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "duration" and private_files(tmp_path) == [] and src.fake_store.keys() == []


@needs_ffmpeg
def test_missing_ffmpeg_is_an_actionable_dependency_error(monkeypatch, tmp_path, media):
    m = media["dash16"]
    monkeypatch.setattr(audio.shutil, "which", lambda name: None)
    monkeypatch.setattr(audio, "TOOL_DIRS", ())
    monkeypatch.setattr(audio.find_tool, "__defaults__", ((),))
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), script={"/tickets": [ticket()],
                                                                      "/dl/tid": [dl_answer(tidal_mpd(m))]})
    with pytest.raises(DependencyMissing) as e:
        src.resolve(TID)
    assert e.value.reason == "ffmpeg_missing" and "install" in str(e.value) and "ffmpeg" in str(e.value).lower()
    assert src.fake_cdn.calls == [] and private_files(tmp_path) == []


# ---------- fences: clear / forget / cancel ----------

@needs_ffmpeg
def test_clear_during_the_final_segment_body_keeps_nothing(monkeypatch, tmp_path, media):
    m = media["dash16"]
    routes = dash_routes(m)
    last = len(m["segs"])
    holder = {}

    def final_body(url, headers):
        def on_chunk(i, size, n):
            if i + size >= n:  # the final chunk of the final body
                holder["src"].clear()
        return Resp(200, m["segs"][-1], on_chunk=on_chunk)
    routes["cdn"][f"{CDN}/{last}.mp4"] = final_body
    src = make(monkeypatch, tmp_path, routes=routes, script={"/tickets": [ticket()],
                                                              "/dl/tid": [dl_answer(tidal_mpd(m))]})
    holder["src"] = src
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason in ("superseded", "cancelled") and private_files(tmp_path) == [] and src.fake_store.keys() == []


@needs_ffmpeg
@pytest.mark.parametrize("when", ["after_ffmpeg", "after_probe"])
def test_forget_after_conversion_cannot_publish_a_stale_file(monkeypatch, tmp_path, media, when):
    m = media["dash16"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), script={"/tickets": [ticket()],
                                                                      "/dl/tid": [dl_answer(tidal_mpd(m))]})
    target = "to_flac" if when == "after_ffmpeg" else "probe"
    real = getattr(audio, target)

    def then_forget(*a, **k):
        out = real(*a, **k)
        src.forget(TID)
        return out
    monkeypatch.setattr(audio, target, then_forget)
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason == "superseded" and private_files(tmp_path) == [] and src.fake_store.keys() == []


@needs_ffmpeg
def test_switch_off_or_clear_at_publish_deletes_the_finished_file(monkeypatch, tmp_path, media):
    m = media["dash16"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), script={"/tickets": [ticket()],
                                                                      "/dl/tid": [dl_answer(tidal_mpd(m))]})
    real = audio.sha256_file

    def then_off(*a, **k):
        out = real(*a, **k)
        monkeypatch.setattr(src, "enabled", lambda: False)
        return out
    monkeypatch.setattr(audio, "sha256_file", then_off)
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason == "superseded" and private_files(tmp_path) == []


@needs_ffmpeg
def test_clear_drops_live_files_and_stale_entries(monkeypatch, tmp_path, media):
    m = media["dash16"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), script={"/tickets": [ticket()],
                                                                      "/dl/tid": [dl_answer(tidal_mpd(m))]})
    entry = src.resolve(TID)
    assert src.usable(TID, entry)
    src.clear()
    assert not os.path.exists(entry["file"]) and not src.usable(TID, entry) and src.fake_store.keys() == []
    monkeypatch.setattr(src, "enabled", lambda: False)
    assert not src.usable(TID, entry)


@needs_ffmpeg
def test_caller_cancel_stops_the_download(monkeypatch, tmp_path, media):
    m = media["dash16"]
    cancel = threading.Event()
    routes = dash_routes(m)
    seg = routes["cdn"][f"{CDN}/2.mp4"]
    routes["cdn"][f"{CDN}/2.mp4"] = lambda u, h: (cancel.set(), Resp(200, seg))[1]
    src = make(monkeypatch, tmp_path, routes=routes, script={"/tickets": [ticket()],
                                                              "/dl/tid": [dl_answer(tidal_mpd(m))]})
    with pytest.raises(TidalError) as e:
        src.resolve(TID, cancel=cancel)
    assert e.value.reason == "cancelled" and private_files(tmp_path) == []
    assert f"{CDN}/3.mp4?{TOKEN}" not in [u for u, _ in src.fake_cdn.calls]


def test_late_gateway_answer_after_clear_is_not_used(monkeypatch, tmp_path):
    holder = {}

    def late(body, headers):
        holder["src"].clear()
        return dl_answer(bts(), mime="application/vnd.tidal.bts")
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/tid": [late]})
    holder["src"] = src
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason == "superseded" and src.fake_cdn.calls == []


def test_logs_and_errors_carry_no_url_ticket_or_token(monkeypatch, tmp_path, caplog):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/tid": [
        dl_answer(bts(url=f"https://evil.example/x?{TOKEN}"), mime="application/vnd.tidal.bts")]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    text = caplog.text + str(e.value)
    assert TOKEN not in text and TICKET not in text and "evil.example" not in text and tidal.PUBLIC_TOKEN not in text


# ---------- the MPD parser's gates ----------

GOOD_MPD = ('<?xml version="1.0" encoding="UTF-8"?><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" '
            'mediaPresentationDuration="PT12.088S" profiles="urn:mpeg:dash:profile:isoff-main:2011"><Period id="0">'
            '<AdaptationSet id="0" contentType="audio" mimeType="audio/mp4" segmentAlignment="true">'
            '<Representation id="FLAC,44100,16" codecs="flac" bandwidth="900000" audioSamplingRate="44100">'
            f'<SegmentTemplate timescale="44100" initialization="{CDN}/0.mp4?{TOKEN}&amp;a=1" '
            f'media="{CDN}/$Number$.mp4?{TOKEN}&amp;a=1" startNumber="1"><SegmentTimeline>'
            '<S d="179712" r="1"/><S d="173664"/></SegmentTimeline></SegmentTemplate></Representation>'
            '</AdaptationSet></Period></MPD>')


def test_mpd_parses_tidal_shape():
    info = tidal.parse_mpd(GOOD_MPD)
    assert info["kind"] == "dash" and info["init"] == f"{CDN}/0.mp4?{TOKEN}&a=1"
    assert info["media"] == [f"{CDN}/{n}.mp4?{TOKEN}&a=1" for n in (1, 2, 3)]
    assert abs(info["duration"] - 533088 / 44100) < 1e-9 and info["sample_rate"] == 44100
    shifted = tidal.parse_mpd(GOOD_MPD.replace('startNumber="1"', 'startNumber="0"'))
    assert shifted["media"][0] == f"{CDN}/0.mp4?{TOKEN}&a=1"


@pytest.mark.parametrize("mutate, reason", [
    (lambda t: '<!DOCTYPE MPD [<!ENTITY x "y">]>' + t.split("?>", 1)[1], "manifest"),
    (lambda t: t.replace("<Period", '<?php x?><Period'), "manifest"),
    (lambda t: t.replace("<Representation", '<ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011"/>'
                                            '<Representation'), "encrypted"),
    (lambda t: t.replace("$Number$", "$Time$"), "manifest"),
    (lambda t: t.replace("$Number$", "$Number%05d$"), "manifest"),
    (lambda t: t.replace("$Number$.mp4", "$Number$-$RepresentationID$.mp4"), "manifest"),
    (lambda t: t.replace('r="1"', 'r="-1"'), "manifest"),
    (lambda t: t.replace('r="1"', 'r="' + "9" * 40 + '"'), "manifest"),
    (lambda t: t.replace('d="173664"', 'd="NaN"'), "manifest"),
    (lambda t: t.replace('timescale="44100"', 'timescale="0"'), "manifest"),
    (lambda t: t.replace('r="1"', 'r="5000"'), "segments"),
    (lambda t: t.replace('d="179712" r="1"', 'd="441000000" r="1"').replace("PT12.088S", "PT20000.088S"), "duration"),
    (lambda t: t.replace('type="static"', 'type="dynamic"'), "manifest"),
    (lambda t: t.replace("PT12.088S", "PT30S"), "manifest"),
    (lambda t: t.replace("PT12.088S", "P1DT12S"), "manifest"),
    (lambda t: t.replace('codecs="flac"', 'codecs="mp4a.40.2"'), "not_flac"),
    (lambda t: t.replace('mimeType="audio/mp4"', 'mimeType="audio/webm"'), "not_flac"),
    (lambda t: t.replace("</Representation>", '</Representation><Representation codecs="flac"><SegmentTemplate/>'
                                              '</Representation>'), "manifest"),
    (lambda t: t.replace("<Period", "<BaseURL>https://x.audio.tidal.com/</BaseURL><Period"), "manifest"),
    (lambda t: t.replace("</Period>", '</Period><Period id="1"/>'), "manifest"),
    (lambda t: t.replace(CDN, "https://evil.example/m"), "url"),
    (lambda t: t.replace(CDN, "https://audio.tidal.com/m"), "url"),
    (lambda t: t.replace(CDN, "https://x.audio.tidal.com.evil/m"), "url"),
    (lambda t: t.replace(CDN, "http://sp-ad-fa.audio.tidal.com/m"), "url"),
    (lambda t: t.replace(CDN, "https://u@sp-ad-fa.audio.tidal.com/m"), "url"),
    (lambda t: t.replace(CDN, "https://sp-ad-fa.audio.tidal.com:444/m"), "url"),
    (lambda t: t.replace(f'media="{CDN}', 'media="/relative'), "url"),
    (lambda t: t.replace(f'media="{CDN}', 'media="https://[::1'), "url"),
    (lambda t: t.replace("<SegmentTimeline>", "<SegmentTimeline><X/>"), "manifest"),
    (lambda t: t.replace("<MPD ", "<NotMPD ").replace("</MPD>", "</NotMPD>"), "manifest"),
    (lambda t: t[:-20], "manifest"),
    (lambda t: t.replace('initialization="', 'initialization="$Number$'), "manifest"),
    (lambda t: t.replace('<S d="179712" r="1"/><S d="173664"/>', ""), "segments"),
    (lambda t: t.replace("<Period", "<Period>" + "<a>" * 20 + "</a>" * 20 + "</Period><Period"), "manifest"),
])
def test_mpd_gates(mutate, reason):
    with pytest.raises(StreamRefused) as e:
        tidal.parse_mpd(mutate(GOOD_MPD))
    assert e.value.reason == reason


def test_billion_laughs_and_external_entities_never_expand():
    bomb = ('<?xml version="1.0"?><!DOCTYPE MPD [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;">]>'
            '<MPD>&b;</MPD>')
    ext = '<?xml version="1.0"?><!DOCTYPE MPD SYSTEM "file:///etc/passwd"><MPD/>'
    for text in (bomb, ext):
        with pytest.raises(StreamRefused) as e:
            tidal.parse_mpd(text)
        assert e.value.reason == "manifest"


def test_download_answer_gates():
    with pytest.raises(StreamRefused) as e:
        tidal.parse_download({"data": {"manifest": "A" * (tidal._MANIFEST_B64_MAX + 4)}}, TID)
    assert e.value.reason == "manifest"
    with pytest.raises(StreamRefused):
        tidal.parse_download({"data": {"manifest": b64("neither")}}, TID)
    with pytest.raises(StreamRefused):
        tidal.parse_download({"nodata": True}, TID)
    rate_conflict = dl_answer(GOOD_MPD, rate=48000)
    with pytest.raises(StreamRefused) as e:
        tidal.parse_download(rate_conflict, TID)
    assert e.value.reason == "manifest"
    huge = dl_answer(GOOD_MPD)
    huge["data"]["bitDepth"] = 10 ** 400
    assert tidal.parse_download(huge, TID)["bit_depth"] is None
    assert tidal.satisfies({"bit_depth": None, "sample_rate": 44100, "audio_quality": "LOSSLESS"}, "LOSSLESS")
    assert not tidal.satisfies({"bit_depth": 24, "sample_rate": 44100, "audio_quality": "LOSSLESS"}, "LOSSLESS")
    assert not tidal.satisfies({"bit_depth": 16, "sample_rate": 96000, "audio_quality": "LOSSLESS"}, "LOSSLESS")
    assert tidal.satisfies({"bit_depth": 24, "sample_rate": 96000, "audio_quality": ""}, "HI_RES_LOSSLESS")
    assert not tidal.satisfies({"bit_depth": 16, "sample_rate": 44100, "audio_quality": "HI_RES"}, "HI_RES_LOSSLESS")


@needs_ffmpeg
def test_converted_audio_decides_quality_not_the_claims(monkeypatch, tmp_path, media):
    """Every claim says CD lossless (16 bit / 44.1 kHz), the segments hold 24 bit / 96 kHz: refused after probing."""
    m = media["dash24"]
    lying = {**m, "mpd": m["mpd"].replace('audioSamplingRate="96000"', 'audioSamplingRate="44100"')}
    assert lying["mpd"] != m["mpd"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), script={
        "/tickets": [ticket()], "/dl/tid": [dl_answer(tidal_mpd(lying), quality="LOSSLESS", bits=16, rate=44100)]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "quality" and private_files(tmp_path) == [] and src.fake_store.keys() == []


@needs_ffmpeg
def test_forget_racing_the_publish_itself_is_fenced_under_the_store_lock(monkeypatch, tmp_path, media):
    m = media["dash16"]
    src = make(monkeypatch, tmp_path, routes=dash_routes(m), script={"/tickets": [ticket()],
                                                                      "/dl/tid": [dl_answer(tidal_mpd(m))]})
    real = src.fake_store.publish

    def forget_then_publish(key, path, fence):
        src.forget(TID)  # lands after every earlier check, right before the entry would be kept
        return real(key, path, fence)
    monkeypatch.setattr(src.fake_store, "publish", forget_then_publish)
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason == "superseded" and private_files(tmp_path) == [] and src.fake_store.keys() == []


# ---------- every DASH number is typed; metadata is fenced per id ----------

@pytest.mark.parametrize("mutate", [
    lambda t: t.replace('<S d="179712" r="1"/><S d="173664"/>', "<S/>"),
    lambda t: t.replace('<S d="173664"/>', '<S r="0"/>'),
    lambda t: t.replace('<S d="173664"/>', '<S t="0"/>'),
    lambda t: t.replace('d="173664"', 'd=""'),
    lambda t: t.replace('d="173664"', 'd="0"'),
    lambda t: t.replace('d="173664"', 'd=" 173664"'),
    lambda t: t.replace('d="173664"', 'd="1e5"'),
    lambda t: t.replace('r="1"', 'r=""'),
    lambda t: t.replace('<S d="173664"/>', '<S d="173664" t="x"/>'),
    lambda t: t.replace('timescale="44100"', 'timescale=""'),
    lambda t: t.replace('startNumber="1"', 'startNumber="-1"'),
    lambda t: t.replace('startNumber="1"', 'startNumber="1" presentationTimeOffset="1.5"'),
    lambda t: t.replace('audioSamplingRate="44100"', 'audioSamplingRate="44.1k"'),
    lambda t: t.replace('audioSamplingRate="44100"', 'audioSamplingRate=""'),
])
def test_mpd_missing_or_malformed_numbers_are_typed_manifest_refusals(mutate):
    text = mutate(GOOD_MPD)
    assert text != GOOD_MPD
    with pytest.raises(StreamRefused) as e:
        tidal.parse_mpd(text)
    assert e.value.reason == "manifest"
    with pytest.raises(StreamRefused) as e:
        tidal.parse_download(dl_answer(text), TID)
    assert e.value.reason == "manifest"


def test_mpd_optional_numbers_keep_their_defaults():
    bare = (GOOD_MPD.replace(' timescale="44100"', "").replace(' startNumber="1"', "")
            .replace(' audioSamplingRate="44100"', "").replace(' mediaPresentationDuration="PT12.088S"', "")
            .replace('d="179712" r="1"', 'd="4"').replace('d="173664"', 'd="8" t="4"'))
    info = tidal.parse_mpd(bare)
    assert info["timescale"] == 1 and info["sample_rate"] is None and info["duration"] == 12
    assert info["media"] == [f"{CDN}/{n}.mp4?{TOKEN}&a=1" for n in (1, 2)]


def test_resolve_refuses_a_timeline_entry_without_a_duration_typed(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/tid": [
        dl_answer(GOOD_MPD.replace('<S d="179712" r="1"/><S d="173664"/>', "<S/>"))]})
    with pytest.raises(StreamRefused) as e:
        src.resolve(TID)
    assert e.value.reason == "manifest" and src.fake_cdn.calls == []


def test_forget_during_a_bare_track_fetch_neither_returns_nor_keeps_it():
    s = tidal.Tidal()
    s.enabled = lambda: True
    s._api = lambda *args: (s.forget("77") or {"id": 77, "title": "stale", "duration": 12})
    with pytest.raises(TidalError) as e:
        s.track("77")
    assert e.value.reason == "superseded" and "77" not in s._meta
    s._api = lambda *args: {"id": 77, "title": "fresh", "duration": 12}
    assert s.track("77")["title"] == "fresh" and s._meta["77"][0]["title"] == "fresh"


def test_forget_during_a_track_fetch_neither_returns_nor_keeps_it(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    fresh = Resp(200, json.dumps(track_json(title="Fresh")).encode())
    stale = json.dumps(track_json(title="Stale")).encode()
    src.fake_api.routes[api_url(f"tracks/{TID}")] = lambda u, h: (src.forget(TID), Resp(200, stale))[1]
    with pytest.raises(TidalError) as e:
        src.track(TID)
    assert e.value.reason == "superseded" and TID not in src._meta
    assert src.info(TID) == {} and src.art(TID, 300) is None  # both fetch, both see the same forget, keep nothing
    assert TID not in src._meta
    src.fake_api.routes[api_url(f"tracks/{TID}")] = fresh
    assert src.track(TID)["title"] == "Fresh" and src._meta[TID][0]["title"] == "Fresh"


def test_forget_between_the_fence_and_the_cache_write_keeps_nothing(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    real = src._fence

    def fence_then_forget(snap, *ids):
        real(snap, *ids)
        src.forget(TID)
    monkeypatch.setattr(src, "_fence", fence_then_forget)
    with pytest.raises(TidalError) as e:
        src.track(TID)
    assert e.value.reason == "superseded" and TID not in src._meta


def test_clear_during_a_track_fetch_keeps_nothing(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    stale = json.dumps(track_json(title="Stale")).encode()
    src.fake_api.routes[api_url(f"tracks/{TID}")] = lambda u, h: (src.clear(), Resp(200, stale))[1]
    with pytest.raises(TidalError) as e:
        src.track(TID)
    assert e.value.reason == "superseded" and src._meta == {}


def test_search_begun_before_a_forget_cannot_bring_the_forgotten_song_back(monkeypatch, tmp_path):
    body = json.dumps({"items": [track_json(title="Stale"), track_json(tid="1", title="Other")]}).encode()
    src = make(monkeypatch, tmp_path, script={})
    src.fake_api.routes[api_url("search/tracks")] = lambda u, h: (src.forget(TID), Resp(200, body))[1]
    out = src.search("sine", 5)
    assert [t["id"] for t in out] == ["td:77646168", "td:1"]  # the answer itself is shown, not kept
    assert TID not in src._meta and src._meta["1"][0]["title"] == "Other"
    assert src._searches == {}
    assert src.track(TID)["title"] == "Sine Study"  # fetched afresh, not the search's copy
    assert [u.split("?")[0] for u, _ in src.fake_api.calls] == [api_url("search/tracks"), api_url(f"tracks/{TID}")]
    src.search("sine", 5)
    assert len(src.fake_api.calls) == 3  # the fenced search wasn't remembered


def test_forget_drops_a_remembered_search_that_carries_the_song(monkeypatch, tmp_path):
    body = json.dumps({"items": [track_json(title="Stale")]}).encode()
    other = json.dumps({"items": [track_json(tid="1", title="Other")]}).encode()
    src = make(monkeypatch, tmp_path, script={})
    src.fake_api.routes[api_url("search/tracks")] = lambda u, h: Resp(200, other if "other" in u else body)
    src.search("sine", 5)
    src.search("other", 5)
    src.forget(TID)
    assert TID not in src._meta and list(src._searches) == [("other", 5)]
    src.search("sine", 5)
    src.search("other", 5)
    assert len(src.fake_api.calls) == 3  # only the search that carried the forgotten song is asked again


def test_resolve_fences_from_before_its_metadata_lookup(monkeypatch, tmp_path):
    src = make(monkeypatch, tmp_path, script={})
    real = src.track

    def track_then_forget(native_id, fresh=False):
        meta = real(native_id, fresh)
        src.forget(TID)  # lands after the metadata, before any gateway request
        return meta
    monkeypatch.setattr(src, "track", track_then_forget)
    with pytest.raises(TidalError) as e:
        src.resolve(TID)
    assert e.value.reason == "superseded" and src.fake_host.calls == [] and src.fake_cdn.calls == []


@needs_ffmpeg
def test_forgetting_another_song_leaves_active_audio_alone(monkeypatch, tmp_path, media):
    holder = {}

    def answer(body, headers):
        src = holder["src"]
        abort = src._abort
        src.forget("1")
        assert src._abort is abort and not abort.is_set()
        return dl_answer(bts(), mime="application/vnd.tidal.bts")
    src = make(monkeypatch, tmp_path, script={"/tickets": [ticket()], "/dl/tid": [answer]},
               routes={"cdn": {f"{CDN}/0.flac": lambda u, h: ranged(media["flac16"], h)}})
    holder["src"] = src
    entry = src.resolve(TID)
    assert entry["protocol"] == "progressive" and src.usable(TID, entry) and TID in src._meta
