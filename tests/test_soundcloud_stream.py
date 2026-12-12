"""SoundCloud through the real stream proxy, offline: the fixture source (test_soundcloud's fake api-v2 / CDN session)
resolves, streamer caches and serves, and Flask answers /api/stream. The proxy's own CDN requests go to a fake
cookie-less pool (`streamer._checked_session`); the legacy pool is never used for SoundCloud.

HLS: the normalized media playlist is answered as is (200, application/vnd.apple.mpegurl, no-store, exact length, a
Range ignored) and nothing is asked upstream for it. Progressive MP3: the existing Range/piece proxy, with the URL and
every redirect hop checked against the CDN before it is asked.
"""
import re
import time
from types import SimpleNamespace
from urllib.parse import urlsplit

import pytest
import requests

import app
import config
import settings
import sources
import streamer
from sources import soundcloud
from sources.base import BROWSER_UA
from test_soundcloud import CDN, MP3_FILE, NOW, SIG, FakeSession, Resp, as_json, playlist, routes

TID = "sc:242136202"  # HLS (aac_160k)
MP3 = "sc:312132953"  # progressive (mp3_0_0)
MP3_PATH = "cf-media.sndcdn.com/EJQB3PLAUfIT.128.mp3"
MP3_STREAM = "api-v2.soundcloud.com/media/soundcloud:tracks:312132953/aaaa-2/stream/progressive"
HLS_STREAM = "api-v2.soundcloud.com/media/soundcloud:tracks:242136202/e7447802-9fd9-4077-9696-849572c54ac8/stream/hls"
EXPIRE = 1792729337  # the fixture playlist's segment signatures
FILE = bytes(i % 251 for i in range(1946852))  # the MP3 file the fake CDN serves (its probe says 1946852 B)
PLAYLIST_URL = f"{CDN}/playlist.m3u8?{SIG}"
MANIFEST = soundcloud.normalize_media_playlist(playlist(), PLAYLIST_URL, 25.018)[0]
SECRETS = ("Signature", "Policy", "Key-Pair-Id", "client_id", "track_authorization")


class Up:
    def __init__(self, status, body=b"", headers=None, drop=None):
        self.status_code, self.body, self.drop = status, body, drop
        self.headers = requests.structures.CaseInsensitiveDict(headers or {})
        self.closed = False

    def iter_content(self, _size):
        stop = len(self.body) if self.drop is None else self.drop
        for i in range(0, stop, 64 * 1024):
            yield self.body[i:min(i + 64 * 1024, stop)]
        if self.drop is not None:
            raise requests.exceptions.ChunkedEncodingError("connection broken: IncompleteRead")

    def close(self):
        self.closed = True


def serve(data, mime="audio/mpeg"):
    """A CDN route serving `data` with Range support."""
    def route(url, headers):
        m = re.fullmatch(r"bytes=(\d+)-(\d*)", headers.get("Range", ""))
        if not m:
            return Up(200, data, {"Content-Type": mime, "Content-Length": str(len(data))})
        a = int(m.group(1))
        b = min(int(m.group(2)) if m.group(2) else len(data) - 1, len(data) - 1)
        return Up(206, data[a:b + 1], {"Content-Type": mime, "Content-Length": str(b - a + 1),
                                       "Content-Range": f"bytes {a}-{b}/{len(data)}"})
    return route


def redirect(location):
    return lambda url, headers: Up(302, b"", {"Location": location} if location is not None else {})


class FakeCDN:
    """The proxy's cookie-less pool: routes "host/path" to callable(url, headers); records every request."""

    def __init__(self):
        self.routes, self.calls = {MP3_PATH: serve(FILE)}, []

    def get(self, url, headers=None, stream=False, timeout=None, allow_redirects=True):
        assert allow_redirects is False and stream is True and timeout
        self.calls.append((url, dict(headers or {})))
        u = urlsplit(url)
        route = self.routes.get(f"{u.hostname}{u.path}")
        if route is None:
            raise requests.ConnectionError(f"Max retries exceeded with url: {url}")  # requests' text has the URL
        return route(url, dict(headers or {}))

    def hosts(self):
        return [urlsplit(u).hostname for u, _ in self.calls]


class Forbidden:
    def get(self, *a, **k):
        raise AssertionError("the legacy pool must not be used for a checked source")


def wipe():
    with streamer._lock:
        for d in (streamer._cache, streamer._gen, streamer._served, streamer._fresh_tokens, streamer._inflight):
            d.clear()


@pytest.fixture
def sc(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "SETTINGS_FILE", tmp_path / "settings.json")
    settings.update({"soundcloud": True})
    src = soundcloud.SOURCE
    src.clear()
    fake = FakeSession(routes())
    clock = {"now": NOW}
    monkeypatch.setattr(soundcloud, "_session", fake)
    monkeypatch.setattr(soundcloud.time, "time", lambda: clock["now"])
    monkeypatch.setattr(streamer, "_now", lambda: clock["now"])
    monkeypatch.setattr(streamer, "_sleep", lambda s: None)
    monkeypatch.setitem(sources.SOURCES, "sc", src)
    cdn = FakeCDN()
    monkeypatch.setattr(streamer, "_checked_session", cdn)
    monkeypatch.setattr(streamer, "_session", Forbidden())
    wipe()
    yield SimpleNamespace(src=src, fake=fake, cdn=cdn, clock=clock, client=app.app.test_client())
    wipe()
    src.clear()


def leaks(resp):
    text = resp.get_data(as_text=True)
    return [s for s in SECRETS if s in text]


# ---- HLS ----

def test_hls_is_answered_with_its_normalized_playlist_and_nothing_upstream(sc):
    resp = sc.client.get(f"/api/stream/{TID}")
    assert resp.status_code == 200
    assert resp.headers["Content-Type"] == "application/vnd.apple.mpegurl"
    assert resp.headers["Cache-Control"] == "no-store" and resp.headers["Accept-Ranges"] == "none"
    assert resp.headers["Content-Length"] == str(len(resp.data)) and "Content-Range" not in resp.headers
    assert resp.data == MANIFEST
    lines = resp.data.decode().splitlines()
    assert lines[0] == "#EXTM3U" and lines[-1] == "#EXT-X-ENDLIST"
    assert lines.count("#EXT-X-ENDLIST") == 1
    maps = [ln for ln in lines if ln.startswith("#EXT-X-MAP:")]
    segments = [ln for ln in lines if not ln.startswith("#")]
    assert maps == [f'#EXT-X-MAP:URI="{CDN}/init.mp4?{SIG}"'] and len(segments) == 3
    assert all(s.startswith("https://playback.media-streaming.soundcloud.cloud/") for s in segments)
    assert sc.cdn.calls == []  # AVPlayer fetches the CDN itself; the proxy asked nothing
    assert len(sc.fake.hits("playlist.m3u8")) == 1
    entry = streamer._cache[TID]
    assert entry["protocol"] == "hls" and entry["checked"] == "sc" and entry["expire"] == EXPIRE
    assert entry["mime"] == "application/vnd.apple.mpegurl" and entry["ext"] == "m3u8" and entry["codec"] == "aac"
    assert entry["headers"] == {"User-Agent": BROWSER_UA}
    assert "segments" not in entry and "encrypted" not in entry  # only the checked fields are kept


@pytest.mark.parametrize("rng", ["bytes=0-1", "bytes=100-", "bytes=-5", "bytes=9-3", "nonsense"])
def test_a_range_on_the_playlist_gets_the_whole_playlist(sc, rng):
    sc.client.get(f"/api/stream/{TID}")
    resp = sc.client.get(f"/api/stream/{TID}", headers={"Range": rng})
    assert resp.status_code == 200 and resp.data == MANIFEST and "Content-Range" not in resp.headers
    assert resp.headers["Accept-Ranges"] == "none" and sc.cdn.calls == []


def test_cache_hit_fresh_and_clear(sc):
    sc.client.get(f"/api/stream/{TID}")
    n = len(sc.fake.calls)
    assert sc.client.get(f"/api/stream/{TID}").data == MANIFEST
    assert len(sc.fake.calls) == n  # a hit: SoundCloud isn't asked again
    assert sc.client.get(f"/api/stream/{TID}?fresh=t1").data == MANIFEST
    assert len(sc.fake.hits("stream/hls")) == 2 and len(sc.fake.hits("tracks/242136202")) == 2  # forgot the track
    n = len(sc.fake.calls)
    sc.client.get(f"/api/stream/{TID}?fresh=t1")  # the same token again: no second eviction
    assert len(sc.fake.calls) == n
    streamer._clear_cache()
    assert sc.client.get(f"/api/stream/{TID}").data == MANIFEST
    assert len(sc.fake.hits("stream/hls")) == 3
    assert sc.cdn.calls == []


def test_a_playlist_whose_signatures_would_end_mid_track_is_resolved_again_then_refused(sc):
    sc.client.get(f"/api/stream/{TID}")
    sc.clock["now"] = EXPIRE - 80  # 80 s left < 25 s track + 60 s
    n = len(sc.fake.hits("stream/hls"))
    resp = sc.client.get(f"/api/stream/{TID}")
    assert resp.status_code == 502 and "expire" in resp.get_json()["error"]
    assert len(sc.fake.hits("stream/hls")) > n  # not served from the cache
    assert not leaks(resp) and sc.cdn.calls == []


def test_prefetch_warms_the_cache(sc):
    assert streamer.prefetch([TID]) == 1
    deadline = time.monotonic() + 5
    while TID not in streamer._cache and time.monotonic() < deadline:
        time.sleep(0.01)
    n = len(sc.fake.calls)
    assert sc.client.get(f"/api/stream/{TID}").data == MANIFEST
    assert len(sc.fake.calls) == n


def test_a_stale_extract_is_dropped_and_resolved_again(sc, monkeypatch):
    real, calls = sc.src.resolve, []

    def resolve(native, turn=None):
        calls.append(native)
        out = real(native, turn)
        if len(calls) == 1:
            assert streamer._invalidate(TID, {"url": "gone"})  # an old entry nobody caches now: no generation bump
            assert TID not in streamer._gen
            streamer._invalidate(TID)  # a ?fresh= / 403 meanwhile: this extract is now stale
        return out

    monkeypatch.setattr(sc.src, "resolve", resolve)
    assert sc.client.get(f"/api/stream/{TID}").data == MANIFEST
    assert len(calls) == 2 and streamer._cache[TID]["gen"] == streamer._gen[TID]


def test_info_says_what_is_cached_without_the_url(sc):
    sc.client.get(f"/api/stream/{TID}")
    body = sc.client.get(f"/api/stream/{TID}/info").get_json()
    assert body["stream"]["codec"] == "aac" and body["stream"]["mime"] == "application/vnd.apple.mpegurl"
    assert body["stream"]["ext"] == "m3u8" and body["stream"]["bitrate"] == 160
    assert not leaks(sc.client.get(f"/api/stream/{TID}/info")) and "http" not in str(body["stream"])


# ---- switched off ----

def test_switched_off_nothing_is_served_from_the_cache_or_fetched(sc):
    sc.client.get(f"/api/stream/{TID}")
    sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=0-9"})
    n, m = len(sc.fake.calls), len(sc.cdn.calls)
    settings.update({"soundcloud": False})
    for tid in (TID, MP3):
        resp = sc.client.get(f"/api/stream/{tid}", headers={"Range": "bytes=0-9"})
        assert resp.status_code == 502 and "off" in resp.get_json()["error"] and not leaks(resp)
    assert len(sc.fake.calls) == n and len(sc.cdn.calls) == m


def test_an_entry_resolved_before_the_switch_off_is_refused_at_open_and_at_the_playlist(sc, monkeypatch):
    sc.client.get(f"/api/stream/{TID}")
    sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=0-9"})
    hls, mp3 = streamer._cache[TID], streamer._cache[MP3]
    m = len(sc.cdn.calls)
    settings.update({"soundcloud": False})
    with pytest.raises(streamer._Refused, match="off"):
        streamer._open(mp3, "bytes=10-19")
    assert len(sc.cdn.calls) == m
    # A request that got the entry just before the switch: neither the playlist nor the file goes out.
    monkeypatch.setattr(streamer, "_resolve", lambda tid, foreground=True: ({TID: hls, MP3: mp3}[tid], "hit"))
    for tid, rng in ((TID, None), (MP3, "bytes=10-19")):
        resp = sc.client.get(f"/api/stream/{tid}", headers={"Range": rng} if rng else {})
        assert resp.status_code == 502 and b"#EXTM3U" not in resp.data and not leaks(resp)
    assert len(sc.cdn.calls) == m


def test_switching_off_in_settings_clears_the_source(sc):
    sc.client.get(f"/api/stream/{TID}")
    assert sc.src._cid and sc.src._tracks
    assert sc.client.patch("/api/settings", json={"soundcloud": False}).status_code == 200
    assert sc.src._cid is None and sc.src._tracks == {}


# ---- progressive ----

def test_progressive_ranges_go_through_the_checked_pool(sc):
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=1000-1999"})
    assert resp.status_code == 206 and resp.data == FILE[1000:2000]
    assert resp.headers["Content-Range"] == "bytes 1000-1999/1946852" and resp.headers["Content-Type"] == "audio/mpeg"
    assert resp.headers["Accept-Ranges"] == "bytes" and resp.headers["Content-Length"] == "1000"
    assert sc.cdn.calls == [(MP3_FILE, {"User-Agent": BROWSER_UA, "Range": "bytes=1000-1999"})]
    entry = streamer._cache[MP3]
    assert entry["protocol"] == "progressive" and entry["expire"] is None and "hls_manifest" not in entry
    whole = sc.client.get(f"/api/stream/{MP3}")
    assert whole.status_code == 200 and whole.data == FILE  # no moov patch: not an MP4
    assert len(sc.fake.hits("stream/progressive")) == 1


def test_a_dropped_body_resumes_on_the_same_file_only(sc):
    state = {"n": 0}
    other = "https://cf-media.sndcdn.com/OTHERFILE.128.mp3?Policy=x&Signature=y2&Key-Pair-Id=z"

    def flaky(url, headers):
        state["n"] += 1
        up = serve(FILE)(url, headers)
        if state["n"] == 1:
            up.drop = 5000
            return up
        sc.fake.routes[MP3_STREAM] = as_json({"url": other})  # the re-resolve after this 403 lands on another file
        return Up(403, b"", {"Content-Type": "text/plain"})

    sc.cdn.routes[MP3_PATH] = flaky
    sc.fake.routes["cf-media.sndcdn.com/OTHERFILE.128.mp3"] = Resp(206, b"\xff", {
        "Content-Type": "audio/mpeg", "Content-Range": "bytes 0-0/1946852"})
    sc.cdn.routes["cf-media.sndcdn.com/OTHERFILE.128.mp3"] = serve(bytes(len(FILE)))
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=0-"})
    assert resp.data == FILE[:5000]  # the refreshed URL is another file: the body stops, never spliced
    assert not any("OTHERFILE" in u for u, _ in sc.cdn.calls)
    assert len(sc.fake.hits("stream/progressive")) == 2 and "OTHERFILE" in streamer._cache[MP3]["url"]


def test_a_dropped_body_carries_on_with_a_new_signature_of_the_same_file(sc):
    state = {"n": 0}

    def flaky(url, headers):
        state["n"] += 1
        up = serve(FILE)(url, headers)
        if state["n"] == 1:
            up.drop = 5000
        elif "Signature=y2" not in url:
            return Up(403, b"", {"Content-Type": "text/plain"})
        return up

    sc.cdn.routes[MP3_PATH] = flaky
    sc.fake.routes[MP3_STREAM] = as_json({"url": MP3_FILE.replace("Signature=y", "Signature=y2")})
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=0-"})
    assert resp.data == FILE


def test_a_mid_song_range_never_moves_to_another_stream(sc, monkeypatch):
    sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=0-99"})
    streamer._invalidate(MP3)
    hls = {"url": PLAYLIST_URL, "headers": {"User-Agent": "x"}, "mime": "application/vnd.apple.mpegurl",
           "ext": "m3u8", "protocol": "hls", "hls_manifest": MANIFEST, "duration": 25.018, "expire": EXPIRE}
    monkeypatch.setattr(sc.src, "resolve", lambda native, turn=None: dict(hls))
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=500-599"})
    assert resp.status_code == 502 and resp.get_json()["block"] == "EXPIRED"
    assert sc.client.get(f"/api/stream/{MP3}").data == MANIFEST  # a reload (from byte 0) takes the new stream


def test_short_signatures_are_resolved_again_rather_than_reused(sc):
    """SoundCloud signs a progressive file for ~4 min. Reef reuses an entry only while its signature outlives the
    track (+60 s), so a later request for a longer-lived track resolves a fresh signature of the same file."""
    signed = MP3_FILE + f"&Expires={NOW + 240}"
    sc.fake.routes[MP3_STREAM] = as_json({"url": signed})
    sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=0-99"})
    assert streamer._cache[MP3]["expire"] == NOW + 240
    sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=100-199"})
    assert len(sc.fake.hits("stream/progressive")) == 1  # 240 s left >= 121.7 s + 60 s: reused
    sc.clock["now"] = NOW + 100  # 140 s left: no longer outlives the track
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=200-299"})
    assert resp.status_code == 206 and resp.data == FILE[200:300]
    assert len(sc.fake.hits("stream/progressive")) == 2


# ---- redirects ----

@pytest.mark.parametrize("location", [
    "https://evil.example/EJQB3PLAUfIT.128.mp3",
    "http://cf-media.sndcdn.com/EJQB3PLAUfIT.128.mp3",
    "https://cf-media.sndcdn.com:8443/a.mp3",
    "https://user:pw@cf-media.sndcdn.com/a.mp3",
    "https://playback.media-streaming.soundcloud.cloud/a.m4s",  # an HLS host is not a file host
    "https://[::1",
    "//evil.example/a.mp3",
    "",
    None,
])
def test_a_redirect_off_the_file_cdn_is_refused_before_it_is_asked(sc, location):
    sc.cdn.routes[MP3_PATH] = redirect(location)
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=0-9"})
    assert resp.status_code == 502
    body = resp.get_json()
    assert body["block"] == "UNKNOWN" and "redirected" in body["error"] and not leaks(resp)
    assert sc.cdn.hosts() == ["cf-media.sndcdn.com"]  # only the first, checked URL went out


def test_redirects_on_the_cdn_are_followed_and_bounded(sc):
    sc.cdn.routes[MP3_PATH] = redirect("/moved/EJQB3PLAUfIT.128.mp3?Policy=x&Signature=y")
    sc.cdn.routes["cf-media.sndcdn.com/moved/EJQB3PLAUfIT.128.mp3"] = serve(FILE)
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=10-19"})
    assert resp.status_code == 206 and resp.data == FILE[10:20]
    assert [urlsplit(u).path for u, _ in sc.cdn.calls] == ["/EJQB3PLAUfIT.128.mp3", "/moved/EJQB3PLAUfIT.128.mp3"]
    sc.cdn.calls.clear()
    sc.cdn.routes[MP3_PATH] = redirect(MP3_FILE)  # to itself, forever
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=10-19"})
    assert resp.status_code == 502 and "too many" in resp.get_json()["error"] and not leaks(resp)
    assert len(sc.cdn.calls) == streamer._HOPS + 1


def test_a_failed_cdn_request_never_echoes_the_signed_url(sc):
    del sc.cdn.routes[MP3_PATH]  # the fake raises ConnectionError with the URL in its text, as requests does
    resp = sc.client.get(f"/api/stream/{MP3}", headers={"Range": "bytes=0-9"})
    assert resp.status_code == 502 and resp.get_json()["block"] == "NETWORK" and not leaks(resp)


def test_private_headers_are_dropped_when_a_redirect_changes_host(sc):
    def check(url, base=None, playlist=False):
        return soundcloud.checked_url(url, lambda h: h in ("a.example", "b.example"), base=base)

    sc.cdn.routes.update({"a.example/x": redirect("https://a.example/y"), "a.example/y": redirect("https://b.example/z"),
                          "b.example/z": serve(b"ok")})
    up = streamer._checked_get("https://a.example/x", check,
                               {"User-Agent": "u", "Authorization": "t", "Cookie": "c", "Range": "bytes=0-1"})
    assert up.status_code == 206
    sent = [h for _, h in sc.cdn.calls]
    assert sent[0] == sent[1] == {"User-Agent": "u", "Authorization": "t", "Cookie": "c", "Range": "bytes=0-1"}
    assert sent[2] == {"User-Agent": "u", "Range": "bytes=0-1"}
    with pytest.raises(streamer._Refused):
        streamer._checked_get("https://c.example/x", check, {})  # the first URL is checked too
    assert len(sc.cdn.calls) == 3


def test_the_checked_pool_never_keeps_cookies():
    assert streamer._checked_session.cookies._policy.allowed_domains() == ()  # no domain may set a cookie
    assert streamer._checked_session is not streamer._session


def test_legacy_sources_keep_requests_own_redirects(monkeypatch):
    seen = []

    class Legacy:
        def get(self, url, **kw):
            seen.append((url, kw))
            return Up(200, b"x")

    monkeypatch.setattr(streamer, "_session", Legacy())
    monkeypatch.setattr(streamer, "_checked_session", Forbidden())
    streamer._open({"url": "https://rr1.googlevideo.com/videoplayback?x=1", "headers": {"User-Agent": "yt"}}, "bytes=0-1")
    assert seen == [("https://rr1.googlevideo.com/videoplayback?x=1",
                     {"headers": {"User-Agent": "yt", "Range": "bytes=0-1"}, "stream": True, "timeout": (10, 60)})]


# ---- malformed entries ----

DROP = object()
HLS_ENTRY = {"url": PLAYLIST_URL, "headers": {"User-Agent": "x"}, "mime": "application/vnd.apple.mpegurl",
             "ext": "m3u8", "protocol": "hls", "hls_manifest": MANIFEST, "duration": 25.018, "codec": "aac",
             "bitrate": 160, "expire": EXPIRE}
MP3_ENTRY = {"url": MP3_FILE, "headers": {"User-Agent": "x"}, "mime": "audio/mpeg", "ext": "mp3",
             "protocol": "progressive", "duration": 121.689, "codec": "mp3", "bitrate": 128, "expire": None}
SEG = f"{CDN}/data000.m4s?{SIG}"
BAD = [
    (HLS_ENTRY, {"protocol": DROP}), (HLS_ENTRY, {"protocol": "dash"}), (HLS_ENTRY, {"protocol": True}),
    (HLS_ENTRY, {"protocol": ["hls"]}), (MP3_ENTRY, {"protocol": None}),
    (HLS_ENTRY, {"url": PLAYLIST_URL.replace("https:", "http:")}), (HLS_ENTRY, {"url": "https://evil.example/p.m3u8"}),
    (HLS_ENTRY, {"url": MP3_FILE}), (MP3_ENTRY, {"url": PLAYLIST_URL}), (MP3_ENTRY, {"url": MP3_FILE + "#x"}),
    (MP3_ENTRY, {"url": "https://u:p@cf-media.sndcdn.com/a.mp3"}), (MP3_ENTRY, {"url": 5}), (MP3_ENTRY, {"url": DROP}),
    (MP3_ENTRY, {"url": "HTTPS://CF-MEDIA.SNDCDN.COM/a.mp3"}),  # not canonical: the check would rewrite it
    (MP3_ENTRY, {"headers": {"Cookie": "a=b"}}), (MP3_ENTRY, {"headers": {"Authorization": "Bearer t"}}),
    (MP3_ENTRY, {"headers": {"User-Agent": "a\r\nX-Evil: 1"}}), (MP3_ENTRY, {"headers": {"User-Agent": 5}}),
    (MP3_ENTRY, {"headers": {5: "x"}}), (MP3_ENTRY, {"headers": "User-Agent: x"}),
    (MP3_ENTRY, {"headers": {"Range": "bytes=0-"}}),
    (HLS_ENTRY, {"mime": "audio/mp4"}), (HLS_ENTRY, {"mime": "application/x-mpegurl"}), (HLS_ENTRY, {"ext": "mp4"}),
    (MP3_ENTRY, {"mime": None}), (MP3_ENTRY, {"ext": "m4a"}), (MP3_ENTRY, {"mime": "audio/mp4", "ext": "mp3"}),
    (HLS_ENTRY, {"duration": DROP}), (HLS_ENTRY, {"duration": True}), (HLS_ENTRY, {"duration": float("nan")}),
    (HLS_ENTRY, {"duration": float("inf")}), (HLS_ENTRY, {"duration": 0}), (HLS_ENTRY, {"duration": -1}),
    (HLS_ENTRY, {"duration": "25"}), (HLS_ENTRY, {"duration": 10 ** 400}), (HLS_ENTRY, {"duration": 48 * 3600 + 1}),
    (HLS_ENTRY, {"expire": DROP}), (HLS_ENTRY, {"expire": None}), (HLS_ENTRY, {"expire": True}),
    (HLS_ENTRY, {"expire": float("nan")}), (HLS_ENTRY, {"expire": str(EXPIRE)}), (HLS_ENTRY, {"expire": 10 ** 400}),
    (HLS_ENTRY, {"expire": 5}), (HLS_ENTRY, {"expire": 1e12}), (MP3_ENTRY, {"expire": False}),
    (MP3_ENTRY, {"expire": float("-inf")}),
    (HLS_ENTRY, {"hls_manifest": DROP}), (HLS_ENTRY, {"hls_manifest": MANIFEST.decode()}),
    (HLS_ENTRY, {"hls_manifest": b""}), (HLS_ENTRY, {"hls_manifest": MANIFEST.replace(b"#EXT-X-ENDLIST\n", b"")}),
    (HLS_ENTRY, {"hls_manifest": MANIFEST + b"#EXT-X-ENDLIST\n"}),
    (HLS_ENTRY, {"hls_manifest": MANIFEST.replace(SEG.encode(), b"data000.m4s")}),
    (HLS_ENTRY, {"hls_manifest": MANIFEST.replace(SEG.encode(), b"https://evil.example/data000.m4s")}),
    (HLS_ENTRY, {"hls_manifest": MANIFEST.replace(f'URI="{CDN}/init.mp4'.encode(), b'URI="https://evil.example/i')}),
    (HLS_ENTRY, {"hls_manifest": MANIFEST.replace(f'URI="{CDN}/init.mp4?{SIG}"'.encode(), b"URI=init.mp4")}),
    (HLS_ENTRY, {"hls_manifest": MANIFEST.replace(b"#EXT-X-VERSION:7\n", b"#EXT-X-VERSION:7\r\n")}),
    (HLS_ENTRY, {"hls_manifest": b"#EXTM3U\n#EXT-X-ENDLIST\n"}),
    (HLS_ENTRY, {"hls_manifest": b"#EXTM3U\n" + b"#" * (2 * 1024 * 1024) + b"\n#EXT-X-ENDLIST\n"}),
    (HLS_ENTRY, {"hls_manifest": b"\xff" + MANIFEST}),
    (MP3_ENTRY, {"hls_manifest": MANIFEST}),
]


def _variant(base, changes):
    out = dict(base)
    for k, v in changes.items():
        if v is DROP:
            out.pop(k, None)
        else:
            out[k] = v
    return out


@pytest.mark.parametrize("base, changes", BAD, ids=[f"{b['protocol']}-{'-'.join(c)}-{i}" for i, (b, c) in enumerate(BAD)])
def test_a_malformed_entry_is_refused_and_never_cached(sc, monkeypatch, base, changes):
    monkeypatch.setattr(sc.src, "resolve", lambda native, turn=None: _variant(base, changes))
    resp = sc.client.get(f"/api/stream/{TID}", headers={"Range": "bytes=0-9"})
    assert resp.status_code == 502 and b"#EXTM3U" not in resp.data and not leaks(resp)
    assert TID not in streamer._cache and sc.cdn.calls == []


def test_the_good_entries_pass_and_extra_fields_are_dropped(sc, monkeypatch):
    extra = {"segments": 3, "encrypted": False, "cookies": "a=b", "client": "evil", "itag": "140", "clen": 5}
    signed = MP3_FILE + "&Expires=1792725000"
    for base, tid in ((HLS_ENTRY, TID), ({**MP3_ENTRY, "url": signed, "expire": 1792724000}, MP3)):
        monkeypatch.setattr(sc.src, "resolve", lambda native, turn=None, b=base: {**b, **extra})
        assert sc.client.get(f"/api/stream/{tid}", headers={"Range": "bytes=0-9"}).status_code in (200, 206)
        entry = streamer._cache[tid]
        assert not {"segments", "encrypted", "cookies"} & set(entry)
        assert entry["itag"] is None and entry["clen"] is None and entry["client"] != "evil"
    assert streamer._cache[MP3]["expire"] == 1792724000  # the source's own expiry, not the URL's Expires


# ---- artwork ----

def test_thumb_allows_soundclouds_art_host_only(monkeypatch):
    art = "https://i1.sndcdn.com/artworks-000143264206-mtz96c-t300x300.jpg"
    assert app.thumb_source(art, 64) == art
    for bad in ("https://i2.sndcdn.com/artworks-x-t300x300.jpg", "http://i1.sndcdn.com/a.jpg",
                "https://i1.sndcdn.com.evil.example/a.jpg", "https://cf-media.sndcdn.com/a.jpg"):
        assert app.thumb_source(bad, 64) is None
    seen = []

    class Art:
        def get(self, url, **kw):
            seen.append((url, kw.get("allow_redirects")))
            return Resp(200, b"\x89PNG....", {"Content-Type": "image/png"})

    monkeypatch.setattr(app, "_art_session", Art())
    with app._tiny_lock:
        app._tiny_art.clear()
    resp = app.app.test_client().get("/api/thumb", query_string={"u": art})
    assert resp.status_code == 200 and resp.headers["Content-Type"] == "image/png"
    assert seen == [(art, False)]
    with app._tiny_lock:
        app._tiny_art.clear()
