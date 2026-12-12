"""SoundCloud (sources/soundcloud.py), offline: a fake session answers soundcloud.com, api-v2 and the CDN.

The payloads are trimmed copies of real api-v2 answers (search/tracks, tracks/<id>, a transcoding's stream JSON) and
of a real aac_160k media playlist (2026-10-22, docs/sources/soundcloud.md): fMP4 AAC with absolute signed URLs on
playback.media-streaming.soundcloud.cloud. Signatures are shortened; nothing here reaches the network.
"""
import copy
import hashlib
import json
import threading
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import pytest
import requests

import config
import settings
import sources
from sources import catalog, soundcloud
from sources.soundcloud import UnsupportedStream, Unavailable

ROOT = Path(__file__).resolve().parent.parent
CID = "AbCdEfGhIjKlMnOpQrStUvWxYz012345"
CID2 = "ZyXwVuTsRqPoNmLkJiHgFeDcBa543210"
CDN = "https://playback.media-streaming.soundcloud.cloud/MbBdtPjFhZLX/aac_160k/e7447802-9fd9-4077-9696-849572c54ac8"
SIG = "expires=1792729337&Policy=eyJTdGF0ZW1lbnQiOltdfQ__&Signature=abc~def&Key-Pair-Id=APKAI6TU7MMXM5DG6EPQ"
MEDIA = "https://api-v2.soundcloud.com/media/soundcloud:tracks:242136202"
PAGE = (b'<!DOCTYPE html><html><head><script>window.__sc_version="1792700000"</script></head><body>'
        b'<script crossorigin src="https://a-v2.sndcdn.com/assets/0-1b2c3d4e.js"></script>'
        b'<script crossorigin src="https://a-v2.sndcdn.com/assets/55-4a15ee4f.js"></script>'
        b'<script crossorigin src="https://evil.example/assets/56-ffff.js"></script></body></html>')
BUNDLE = b'...{e.exports={client_id:"' + CID.encode() + b'",env:"production"}}...'


def playlist(durations=("10.007800", "10.007800", "5.002400"), base=CDN, query=SIG, end=True, extra=()):
    lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:10", "#EXT-X-MEDIA-SEQUENCE:0",
             "#EXT-X-PLAYLIST-TYPE:VOD", f'#EXT-X-MAP:URI="{base}/init.mp4?{query}"', *extra]
    for i, d in enumerate(durations):
        lines += [f"#EXTINF:{d},", f"{base}/data{i:03}.m4s?{query}"]
    if end:
        lines.append("#EXT-X-ENDLIST")
    return "\n".join(lines) + "\n"


def transcoding(preset, protocol, mime, uuid, snipped=False, duration=25018, track=242136202):
    return {"url": f"https://api-v2.soundcloud.com/media/soundcloud:tracks:{track}/{uuid}/stream/{protocol}",
            "preset": preset, "duration": duration, "snipped": snipped,
            "format": {"protocol": protocol, "mime_type": mime}, "quality": "sq", "is_legacy_transcoding": True}


AAC = 'audio/mp4; codecs="mp4a.40.2"'
TRACK = {
    "kind": "track", "id": 242136202, "title": "Never Be Like You feat. Kai", "duration": 25018,
    "full_duration": 25019, "policy": "MONETIZE", "streamable": True, "state": "finished",
    "monetization_model": "AD_SUPPORTED", "track_authorization": "eyJ0eXAiOiJKV1Qi.auth-1",
    "artwork_url": "https://i1.sndcdn.com/artworks-000143264206-mtz96c-large.jpg",
    "permalink_url": "https://soundcloud.com/flume/never-be-like-you-feat-kai",
    "publisher_metadata": {"artist": "Flume", "album_title": "Skin", "isrc": "au-ff6-15-00123"},
    "user": {"username": "Flume", "avatar_url": "https://i1.sndcdn.com/avatars-000614567-abc123-large.jpg"},
    "media": {"transcodings": [
        transcoding("abr_sq", "hls", "audio/mpegurl", "e1537bf3-3078-4f47-81db-c7e5e976bc3c"),
        transcoding("aac_96k", "hls", AAC, "445c3d94-78ff-485b-8fb5-77b0d6ac4f9d"),
        transcoding("aac_160k", "hls", AAC, "e7447802-9fd9-4077-9696-849572c54ac8"),
    ]},
}
MP3_TRACK = {
    "kind": "track", "id": 312132953, "title": "Ambient CC", "duration": 121689, "full_duration": 121689,
    "policy": "ALLOW", "streamable": True, "track_authorization": "auth-mp3",
    "artwork_url": None, "user": {"username": "someone", "avatar_url": "https://i1.sndcdn.com/avatars-x-large.jpg"},
    "media": {"transcodings": [
        transcoding("mp3_0_0", "hls", "audio/mpeg", "aaaa-1", duration=121689, track=312132953),
        transcoding("mp3_0_0", "progressive", "audio/mpeg", "aaaa-2", duration=121689, track=312132953),
    ]},
}
SNIP = {**copy.deepcopy(MP3_TRACK), "id": 1381164976, "policy": "SNIP", "duration": 30000, "full_duration": 194638,
        "media": {"transcodings": [transcoding("mp3_1_0", "progressive", "audio/mpeg", "s-1", snipped=True,
                                               duration=30000, track=1381164976)]}}
DRM = {**copy.deepcopy(TRACK), "id": 1367286193, "media": {"transcodings": [
    transcoding("aac_160k", "cbc-encrypted-hls", AAC, "d-1", track=1367286193),
    transcoding("aac_160k", "ctr-encrypted-hls", AAC, "d-2", track=1367286193)]}}
MP3_FILE = "https://cf-media.sndcdn.com/EJQB3PLAUfIT.128.mp3?Policy=x&Signature=y&Key-Pair-Id=z"


class Resp:
    def __init__(self, status=200, body=b"", headers=None):
        self.status_code, self.body, self.headers = status, body, requests.structures.CaseInsensitiveDict(headers or {})

    def iter_content(self, _size):
        for i in range(0, len(self.body), 1000):
            yield self.body[i:i + 1000]

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def as_json(obj, status=200):
    return Resp(status, json.dumps(obj).encode(), {"Content-Type": "application/json"})


def m3u8(text, status=200):
    return Resp(status, text.encode(), {"Content-Type": "application/vnd.apple.mpegurl"})


class FakeSession:
    """Routes "host/path" to a Resp, a list of Resps (one per call, the last repeats) or a callable(url, headers)."""

    def __init__(self, routes):
        self.routes, self.calls = routes, []

    def get(self, url, headers=None, timeout=None, stream=False, allow_redirects=True):
        assert allow_redirects is False and stream is True and timeout
        self.calls.append((url, dict(headers or {})))
        u = urlsplit(url)
        route = self.routes.get(f"{u.hostname}{u.path}")
        if route is None:
            raise requests.ConnectionError(f"no route for {u.hostname}{u.path}")
        if callable(route):
            return route(url, headers or {})
        if isinstance(route, list):
            return route.pop(0) if len(route) > 1 else route[0]
        return route

    def hits(self, fragment):
        return [c for c in self.calls if fragment in c[0]]


def routes(**extra):
    r = {
        "soundcloud.com/": Resp(200, PAGE, {"Content-Type": "text/html"}),
        "a-v2.sndcdn.com/assets/55-4a15ee4f.js": Resp(200, BUNDLE, {"Content-Type": "application/javascript"}),
        "a-v2.sndcdn.com/assets/0-1b2c3d4e.js": Resp(200, b"no id here", {}),
        "api-v2.soundcloud.com/tracks/242136202": as_json(TRACK),
        "api-v2.soundcloud.com/tracks/312132953": as_json(MP3_TRACK),
        "api-v2.soundcloud.com/tracks/1381164976": as_json(SNIP),
        "api-v2.soundcloud.com/tracks/1367286193": as_json(DRM),
        "api-v2.soundcloud.com/search/tracks": as_json({"collection": [SNIP, TRACK, DRM, MP3_TRACK]}),
        "api-v2.soundcloud.com/media/soundcloud:tracks:242136202/e7447802-9fd9-4077-9696-849572c54ac8/stream/hls":
            as_json({"url": f"{CDN}/playlist.m3u8?{SIG}"}),
        "api-v2.soundcloud.com/media/soundcloud:tracks:242136202/445c3d94-78ff-485b-8fb5-77b0d6ac4f9d/stream/hls":
            as_json({"url": f"{CDN.replace('aac_160k', 'aac_96k')}/playlist.m3u8?{SIG}"}),
        # The adaptive master's stream answers 404 publicly (as it did live).
        "api-v2.soundcloud.com/media/soundcloud:tracks:242136202/e1537bf3-3078-4f47-81db-c7e5e976bc3c/stream/hls":
            as_json({}, 404),
        "api-v2.soundcloud.com/media/soundcloud:tracks:312132953/aaaa-2/stream/progressive":
            as_json({"url": MP3_FILE}),
        "playback.media-streaming.soundcloud.cloud/MbBdtPjFhZLX/aac_160k/e7447802-9fd9-4077-9696-849572c54ac8/"
        "playlist.m3u8": m3u8(playlist()),
        "playback.media-streaming.soundcloud.cloud/MbBdtPjFhZLX/aac_96k/e7447802-9fd9-4077-9696-849572c54ac8/"
        "playlist.m3u8": m3u8(playlist(base=CDN.replace("aac_160k", "aac_96k"))),
        "cf-media.sndcdn.com/EJQB3PLAUfIT.128.mp3": Resp(206, b"\xff", {"Content-Type": "audio/mpeg",
                                                                        "Content-Range": "bytes 0-0/1946852"}),
    }
    r.update(extra)
    return r


NOW = 1792729337 - 7000  # the fixtures' signatures expire ~2 h after this (as real ones do)


@pytest.fixture
def sc(monkeypatch):
    """A fresh, enabled SoundCloud source on a fake session at NOW; `sc.fake` is the session."""
    fake = FakeSession(routes())
    monkeypatch.setattr(soundcloud, "_session", fake)
    monkeypatch.setattr(soundcloud.time, "time", lambda: NOW)
    src = soundcloud.SoundCloud()
    monkeypatch.setattr(src, "enabled", lambda: True)
    src.fake = fake
    return src


# ---- registration and provenance ----

def test_registered_but_off_by_default(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "SETTINGS_FILE", tmp_path / "settings.json")
    src = soundcloud.SOURCE
    assert (src.key, src.name, src.can_keep) == ("sc", "SoundCloud", False)
    assert config.SOUNDCLOUD is False and settings.SCHEMA["soundcloud"]["type"] == "bool"
    assert settings.get("soundcloud") is False and src.enabled() is False
    assert "sc" not in sources.SOURCES and src in sources.ALL
    assert sources.parse("sc:242136202") == ("sc", "242136202") and src.track_id("242136202") == "sc:242136202"


def test_disabled_source_refuses_work_without_network(monkeypatch):
    fake = FakeSession({})
    monkeypatch.setattr(soundcloud, "_session", fake)
    src = soundcloud.SoundCloud()
    with pytest.raises(Unavailable, match="off"):
        src.search("x", 5)
    with pytest.raises(Unavailable, match="off"):
        src.resolve("242136202")
    assert src.info("242136202") == {} and src.art("242136202", 300) is None
    assert fake.calls == []


def test_switching_off_mid_way_stops_before_the_next_request(sc, monkeypatch):
    sc.search("x", 5)
    monkeypatch.setattr(sc, "enabled", lambda: False)
    n = len(sc.fake.calls)
    assert sc.info("1367286193") == {}  # not remembered: would need api-v2
    with pytest.raises(Unavailable, match="off"):
        sc.resolve("242136202")
    assert len(sc.fake.calls) == n


def test_provenance_is_the_registry_entry():
    plan = catalog.PLAN["soundcloud"]
    assert plan == {"key": "sc", "name": "SoundCloud", "version": "1.0.11", "audio": "direct", "status": "implemented"}
    registry = json.loads((ROOT / "sources" / catalog.REGISTRY_FILE).read_bytes())
    entry = next(e for e in registry["extensions"] if e["id"] == "soundcloud")
    assert entry["version"] == "1.0.11"
    assert entry["sha256"] == "0780c6af41a3b3a082ace9c84d83aef3ab5ca81f15bfcce8e8a5cdc2235eabee"
    assert entry["download_url"] == "https://raw.githubusercontent.com/zarzet/SpotiFLAC-Extension/main/extensions/soundcloud.sflx"
    license_text = (ROOT / "sources" / "provenance" / "LICENSE").read_text()
    assert "Apache License" in license_text and "Version 2.0" in license_text
    doc = (ROOT / "docs" / "sources" / "soundcloud.md").read_text()
    assert entry["sha256"] in doc and "1.0.11" in doc and "Apache" in doc
    assert hashlib.sha256((ROOT / "sources" / catalog.REGISTRY_FILE).read_bytes()).hexdigest() == catalog.REGISTRY_SHA256


def test_cookies_are_never_kept():
    assert soundcloud._session.cookies._policy.is_not_allowed("soundcloud.com")
    assert soundcloud._session.cookies._policy.is_not_allowed(".soundcloud.com")


# ---- URL checks ----

@pytest.mark.parametrize("url", [
    "http://playback.media-streaming.soundcloud.cloud/a/init.mp4",
    "https://playback.media-streaming.soundcloud.cloud.evil.com/a.m4s",
    "https://evilmedia-streaming.soundcloud.cloud/a.m4s",
    "https://media-streaming.soundcloud.cloud/a.m4s",
    "https://user:pw@playback.media-streaming.soundcloud.cloud/a.m4s",
    "https://playback.media-streaming.soundcloud.cloud:8443/a.m4s",
    "https://playback.media-streaming.soundcloud.cloud/a.m4s#frag",
    'https://playback.media-streaming.soundcloud.cloud/a".m4s',
    "https://playback.media-streaming.soundcloud.cloud/a b.m4s",
    "https://cf-media.sndcdn.com/x.mp3",  # a progressive host isn't an HLS host
    "//evil.example/a.m4s",
    "",
    None,
])
def test_hls_urls_off_the_cdn_are_refused(url):
    assert soundcloud.checked_url(url, soundcloud._HLS_HOST, base=f"{CDN}/playlist.m3u8?{SIG}") is None


def test_relative_and_default_port_urls_become_absolute():
    base = f"{CDN}/playlist.m3u8?{SIG}"
    assert soundcloud.checked_url("data000.m4s?a=1", soundcloud._HLS_HOST, base=base) == f"{CDN}/data000.m4s?a=1"
    assert soundcloud.checked_url("https://PLAYBACK.media-streaming.soundcloud.cloud:443/x.m4s", soundcloud._HLS_HOST) \
        == "https://playback.media-streaming.soundcloud.cloud/x.m4s"
    assert soundcloud.checked_url("https://cf-hls-media.sndcdn.com/x.m4s", soundcloud._HLS_HOST)


def test_signed_expiry_reads_expires_or_the_cloudfront_policy():
    import base64
    policy = base64.b64encode(json.dumps({"Statement": [{"Resource": "x", "Condition": {
        "DateLessThan": {"AWS:EpochTime": 1792721849}}}]}).encode()).decode()
    policy = policy.replace("+", "-").replace("=", "_").replace("/", "~")
    assert soundcloud.signed_expiry(f"{CDN}/a.m4s?{SIG}") == 1792729337
    assert soundcloud.signed_expiry(f"https://cf-media.sndcdn.com/a.mp3?Policy={policy}&Signature=s") == 1792721849
    assert soundcloud.signed_expiry("https://cf-media.sndcdn.com/a.mp3?Policy=not-json") is None


# ---- tracks ----

def test_parse_track_ranks_full_aac_first_and_keeps_ids():
    meta = soundcloud.parse_track(TRACK)
    assert meta["id"] == "242136202" and meta["playable"]
    assert [c["preset"] for c in meta["candidates"]] == ["aac_160k", "aac_96k", "abr_sq"]
    assert meta["candidates"][-1]["master"] is True
    assert (meta["artist"], meta["album"], meta["isrc"]) == ("Flume", "Skin", "AUFF61500123")
    assert meta["art"] == "https://i1.sndcdn.com/artworks-000143264206-mtz96c-t500x500.jpg"
    mp3 = soundcloud.parse_track(MP3_TRACK)
    assert [(c["protocol"], c["codec"]) for c in mp3["candidates"]] == [("progressive", "mp3")]  # MP3 HLS skipped
    assert mp3["art"] == "https://i1.sndcdn.com/avatars-x-t500x500.jpg"


@pytest.mark.parametrize("change", [
    {"policy": "SNIP"}, {"policy": "BLOCK"}, {"policy": "SOMETHING_NEW"}, {"streamable": False},
    {"access": "preview"}, {"access": "blocked"}, {"state": "processing"},
    {"duration": 30000, "full_duration": 194638},  # a 30 s preview of a longer track, even under MONETIZE
])
def test_previews_and_blocked_tracks_are_not_playable(change):
    meta = soundcloud.parse_track({**copy.deepcopy(TRACK), **change})
    assert meta["playable"] is False and meta["candidates"] == []


@pytest.mark.parametrize("tc", [
    transcoding("aac_160k", "hls", AAC, "u", snipped=True),
    transcoding("aac_160k", "hls", AAC, "u", snipped="false"),
    transcoding("aac_160k_preview", "hls", AAC, "u"),
    transcoding("aac_160k", "hls", AAC, "u", duration=30000),  # shorter than the track
    transcoding("aac_160k", "cbc-encrypted-hls", AAC, "u"),
    transcoding("aac_160k", "ctr-encrypted-hls", AAC, "u"),
    transcoding("opus_0_0", "hls", 'audio/ogg; codecs="opus"', "u"),
    transcoding("aac_160k", "hls", AAC, "u", track=999),  # another track's stream
    {**transcoding("aac_160k", "hls", AAC, "u"), "url": "https://evil.example/media/soundcloud:tracks:242136202/u/stream/hls"},
    {**transcoding("aac_160k", "hls", AAC, "u"), "url": MEDIA + "/u/stream/progressive"},  # protocol mismatch
    {**transcoding("aac_160k", "hls", AAC, "u"), "url": MEDIA + "/u/stream/hls?client_id=x"},
])
def test_unplayable_transcodings_are_skipped(tc):
    meta = soundcloud.parse_track({**copy.deepcopy(TRACK), "media": {"transcodings": [tc]}})
    assert meta["candidates"] == [] and meta["playable"] is False


def test_parse_track_rejects_non_tracks():
    for bad in (None, [], {"id": True}, {"id": "abc"}, {"id": 0}, {**TRACK, "kind": "playlist"}):
        assert soundcloud.parse_track(bad) is None


# ---- HLS ----

def test_real_shaped_media_playlist_passes_unchanged_but_for_titles():
    body, info = soundcloud.normalize_media_playlist(playlist(), f"{CDN}/playlist.m3u8?{SIG}", 25.019)
    assert body.decode() == playlist()
    assert info == {"segments": 3, "duration": 25.018, "encrypted": False, "byteranges": False, "maps": 1,
                    "expire": 1792729337}


def test_relative_uris_are_rewritten_and_comments_dropped():
    text = ("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:10\n# a comment\n#EXT-X-MAP:URI=\"init.mp4?s=1\"\n"
            "#EXTINF:10.0,Some title, with commas\ndata000.m4s?s=1\n#EXTINF:5,\n../aac_160k/data001.m4s\n"
            "#EXT-X-ENDLIST\n")
    body, _ = soundcloud.normalize_media_playlist(text, f"{CDN}/playlist.m3u8?{SIG}", 15)
    assert body.decode().splitlines() == [
        "#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:10", f'#EXT-X-MAP:URI="{CDN}/init.mp4?s=1"',
        "#EXTINF:10.0,", f"{CDN}/data000.m4s?s=1", "#EXTINF:5,",
        f"{CDN.rsplit('/', 1)[0]}/aac_160k/data001.m4s", "#EXT-X-ENDLIST"]


def test_byteranges_and_init_map_ranges_are_made_explicit():
    text = ("#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXT-X-MAP:URI=\"all.mp4\",BYTERANGE=\"800\"\n"
            "#EXTINF:10,\n#EXT-X-BYTERANGE:1000@800\nall.mp4\n#EXT-X-BYTERANGE:900\n#EXTINF:5,\nall.mp4\n"
            "#EXT-X-ENDLIST\n")
    body, info = soundcloud.normalize_media_playlist(text, f"{CDN}/p.m3u8", 15)
    lines = body.decode().splitlines()
    assert f'#EXT-X-MAP:URI="{CDN}/all.mp4",BYTERANGE="800@0"' in lines
    assert lines.count(f"{CDN}/all.mp4") == 2
    assert "#EXT-X-BYTERANGE:1000@800" in lines and "#EXT-X-BYTERANGE:900@1800" in lines
    assert info["byteranges"] is True


def test_aes128_with_a_key_on_the_cdn_is_kept():
    key = f'#EXT-X-KEY:METHOD=AES-128,URI="{CDN}/key.bin?{SIG}",IV=0x00000000000000000000000000000001'
    body, info = soundcloud.normalize_media_playlist(playlist(extra=[key]), f"{CDN}/p.m3u8", 25.018)
    assert key in body.decode().splitlines() and info["encrypted"] is True
    rel = playlist(extra=['#EXT-X-KEY:METHOD=AES-128,URI="key.bin",KEYFORMAT="identity"'])
    assert f'#EXT-X-KEY:METHOD=AES-128,URI="{CDN}/key.bin"' in \
        soundcloud.normalize_media_playlist(rel, f"{CDN}/p.m3u8", 25.018)[0].decode()
    none = soundcloud.normalize_media_playlist(playlist(extra=["#EXT-X-KEY:METHOD=NONE"]), f"{CDN}/p.m3u8", 25.018)
    assert none[1]["encrypted"] is False


@pytest.mark.parametrize("key", [
    '#EXT-X-KEY:METHOD=AES-128,URI="https://evil.example/key"',
    '#EXT-X-KEY:METHOD=AES-128,URI="http://playback.media-streaming.soundcloud.cloud/key"',
    "#EXT-X-KEY:METHOD=AES-128",
    f'#EXT-X-KEY:METHOD=AES-128,URI="{CDN}/k",IV=0x12',
    f'#EXT-X-KEY:METHOD=SAMPLE-AES,URI="{CDN}/k"',
    f'#EXT-X-KEY:METHOD=SAMPLE-AES-CTR,URI="{CDN}/k"',
    f'#EXT-X-KEY:METHOD=AES-128,URI="{CDN}/k",KEYFORMAT="com.apple.streamingkeydelivery"',
    '#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://abc",KEYFORMAT="com.apple.streamingkeydelivery"',
    "#EXT-X-KEY:METHOD=NONE,URI=\"x\"",
])
def test_other_encryption_and_foreign_keys_are_refused(key):
    with pytest.raises(UnsupportedStream):
        soundcloud.normalize_media_playlist(playlist(extra=[key]), f"{CDN}/p.m3u8", 25.018)


@pytest.mark.parametrize("text, why", [
    (playlist(end=False), "doesn't end"),
    (playlist(durations=("10", "10", "10")), "not the full"),  # 30 s preview of a 25 s... or any other length
    (playlist().replace("#EXTM3U\n", ""), "Not an HLS"),
    ("<html>nope</html>", "Not an HLS"),
    (playlist().replace("#EXTINF:10.007800,\n", "", 1), "without a duration"),
    (playlist().replace("#EXTINF:10.007800,", "#EXTINF:abc,", 1), "duration"),
    (playlist().replace("#EXTINF:10.007800,", "#EXTINF:0,", 1), "duration"),
    (playlist().replace("#EXTINF:5.002400,", "#EXTINF:5.002400,\n#EXTINF:5,", 1), "duration"),
    (playlist().replace("#EXT-X-TARGETDURATION:10", "#EXT-X-TARGETDURATION:4"), "TARGETDURATION"),
    (playlist().replace("#EXT-X-TARGETDURATION:10\n", ""), "TARGETDURATION"),
    (playlist().replace(CDN + "/data001", "https://evil.example/data001"), "off SoundCloud"),
    (playlist().replace(CDN + "/data001", CDN.replace("https", "http") + "/data001"), "off SoundCloud"),
    (playlist().replace(f'URI="{CDN}/init.mp4', 'URI="https://evil.example/init.mp4'), "init segment"),
    (playlist() + f"#EXTINF:5,\n{CDN}/late.m4s\n", "after EXT-X-ENDLIST"),
    (playlist(extra=["#EXT-X-DEFINE:NAME=\"h\",VALUE=\"evil.example\""]), "EXT-X-DEFINE"),
    (playlist(extra=['#EXT-X-DATERANGE:ID="ad",X-ASSET-URI="https://evil.example/ad.m3u8"']), "DATERANGE"),
    (playlist(extra=['#EXT-X-SOMETHING:URI="https://evil.example/x"']), "Unsupported HLS tag"),
    (playlist(extra=["#EXT-X-PART-INF:PART-TARGET=1.0"]), "EXT-X-PART"),
    (playlist(extra=["#EXT-X-PLAYLIST-TYPE:LIVE"]), "PLAYLIST-TYPE"),
    (playlist(extra=['#EXT-X-STREAM-INF:BANDWIDTH=1']), "STREAM-INF"),
    (playlist().replace("#EXTINF:5.002400,", "#EXT-X-BYTERANGE:12\n#EXTINF:5.002400,"), "byte range"),
    (playlist().replace("#EXTINF:5.002400,", "#EXT-X-BYTERANGE:abc\n#EXTINF:5.002400,"), "byte range"),
    (playlist().replace("#EXT-X-VERSION:7", "#EXT-X-VERSION:7\x07"), "control characters"),
    (playlist().replace("#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-MEDIA-SEQUENCE:-1"), "MEDIA-SEQUENCE"),
    (playlist(extra=['#EXT-X-MAP:URI="init.mp4",FOO=1']), "EXT-X-MAP"),
    (playlist(extra=['#EXT-X-MAP:URI="a",URI="b"']), "attribute"),
])
def test_malformed_or_partial_playlists_are_refused(text, why):
    with pytest.raises(UnsupportedStream, match=why):
        soundcloud.normalize_media_playlist(text, f"{CDN}/playlist.m3u8?{SIG}", 25.019)


def test_excessive_playlists_are_refused(monkeypatch):
    long = playlist(durations=["10"] * 30)
    with pytest.raises(UnsupportedStream, match="too long"):
        monkeypatch.setattr(soundcloud, "_MAX_SEGMENTS", 20)
        soundcloud.normalize_media_playlist(long, f"{CDN}/p.m3u8")
    monkeypatch.setattr(soundcloud, "_MAX_SEGMENTS", 8000)
    monkeypatch.setattr(soundcloud, "_MAX_HLS_DURATION", 200)
    with pytest.raises(UnsupportedStream, match="too long"):
        soundcloud.normalize_media_playlist(long, f"{CDN}/p.m3u8")


def master(*lines):
    return "#EXTM3U\n#EXT-X-VERSION:7\n" + "\n".join(lines) + "\n"


def test_master_picks_the_default_audio_rendition():
    text = master('#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="lo",URI="lo/playlist.m3u8"',
                  '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="hi",DEFAULT=YES,URI="hi/playlist.m3u8"',
                  '#EXT-X-STREAM-INF:BANDWIDTH=170000,CODECS="mp4a.40.2",AUDIO="a"', "hi/playlist.m3u8")
    assert soundcloud.master_choice(text, f"{CDN}/master.m3u8") == f"{CDN}/hi/playlist.m3u8"


def test_master_picks_the_best_audio_only_variant():
    text = master('#EXT-X-STREAM-INF:BANDWIDTH=100000,CODECS="mp4a.40.2"', "aac_96k/playlist.m3u8",
                  '#EXT-X-STREAM-INF:BANDWIDTH=900000,CODECS="avc1.4d401f,mp4a.40.2",RESOLUTION=640x360', "video.m3u8",
                  '#EXT-X-STREAM-INF:BANDWIDTH=500000,CODECS="avc1.4d401f"', "video2.m3u8",
                  '#EXT-X-STREAM-INF:BANDWIDTH=999999', "unknown.m3u8",
                  '#EXT-X-STREAM-INF:BANDWIDTH=170000,CODECS="mp4a.40.2"', "aac_160k/playlist.m3u8")
    assert soundcloud.master_choice(text, f"{CDN}/m.m3u8") == f"{CDN}/aac_160k/playlist.m3u8"


@pytest.mark.parametrize("text, why", [
    (master('#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="mp4a.40.2"', "https://evil.example/p.m3u8"), "off SoundCloud"),
    (master('#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="avc1.4d401f"', "v.m3u8"), "no audio"),
    (master("#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\"",
            '#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="mp4a.40.2"', "a.m3u8"), "Encrypted"),
    (master("a.m3u8"), "without a variant"),
    (master('#EXT-X-STREAM-INF:BANDWIDTH=x,CODECS="mp4a.40.2"', "a.m3u8"), "BANDWIDTH"),
])
def test_bad_masters_are_refused(text, why):
    with pytest.raises(UnsupportedStream, match=why):
        soundcloud.master_choice(text, f"{CDN}/m.m3u8")


def test_master_and_media_in_one_is_refused():
    with pytest.raises(UnsupportedStream, match="both"):
        soundcloud.is_master(playlist(extra=['#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",URI="x.m3u8"']))


def test_load_hls_follows_nested_masters_within_bounds():
    pages = {f"{CDN}/m1.m3u8": master('#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="mp4a.40.2"', "m2.m3u8"),
             f"{CDN}/m2.m3u8": master('#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",URI="media.m3u8"'),
             f"{CDN}/media.m3u8": playlist()}
    seen = []

    def get(url):
        seen.append(url)
        return url, pages[url]

    url, body, info = soundcloud.load_hls(f"{CDN}/m1.m3u8", 25.018, get)
    assert url == f"{CDN}/media.m3u8" and seen == [f"{CDN}/m1.m3u8", f"{CDN}/m2.m3u8", f"{CDN}/media.m3u8"]
    assert body == playlist().encode() and info["segments"] == 3
    loop = master('#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="mp4a.40.2"', "loop.m3u8")
    calls = []
    with pytest.raises(UnsupportedStream, match="nest"):
        soundcloud.load_hls(f"{CDN}/loop.m3u8", 25.018, lambda u: (calls.append(u), (u, loop))[1])
    assert len(calls) == soundcloud._MAX_DEPTH + 1


# ---- client_id ----

def test_client_id_comes_from_the_newest_bundle_and_is_reused(sc):
    assert sc._client_id() == CID and sc._client_id() == CID
    assert len(sc.fake.hits("://soundcloud.com/")) == 1
    assert [u for u, _ in sc.fake.calls if "sndcdn" in u] == ["https://a-v2.sndcdn.com/assets/55-4a15ee4f.js"]
    assert not sc.fake.hits("evil.example")


def test_client_id_on_the_page_needs_no_bundle(sc):
    sc.fake.routes["soundcloud.com/"] = Resp(200, b'<script>{"client_id":"' + CID2.encode() + b'"}</script>', {})
    assert sc._client_id() == CID2 and not sc.fake.hits("sndcdn")


def test_failed_discovery_backs_off(sc):
    sc.fake.routes["a-v2.sndcdn.com/assets/55-4a15ee4f.js"] = Resp(200, b"nothing", {})
    with pytest.raises(Unavailable, match="client_id"):
        sc._client_id()
    n = len(sc.fake.calls)
    with pytest.raises(Unavailable, match="a moment ago"):
        sc._client_id()
    assert len(sc.fake.calls) == n  # no second scrape
    sc.clear()
    sc.fake.routes["a-v2.sndcdn.com/assets/55-4a15ee4f.js"] = Resp(200, BUNDLE, {})
    assert sc._client_id() == CID


def test_api_401_refreshes_the_client_id_once(sc):
    bundles = [Resp(200, BUNDLE, {}), Resp(200, BUNDLE.replace(CID.encode(), CID2.encode()), {})]
    sc.fake.routes["a-v2.sndcdn.com/assets/55-4a15ee4f.js"] = bundles

    def track(url, _h):
        cid = parse_qs(urlsplit(url).query)["client_id"][0]
        return as_json(TRACK) if cid == CID2 else as_json({"error": "unauthorized"}, 401)

    sc.fake.routes["api-v2.soundcloud.com/tracks/242136202"] = track
    assert sc.track("242136202")["id"] == "242136202"
    assert len(sc.fake.hits("/tracks/242136202")) == 2 and sc._cid[0] == CID2


def test_api_401_twice_gives_up(sc):
    sc.fake.routes["api-v2.soundcloud.com/tracks/242136202"] = as_json({}, 401)
    with pytest.raises(Unavailable, match="401"):
        sc.track("242136202")
    assert len(sc.fake.hits("/tracks/242136202")) == 2


def test_clear_during_discovery_keeps_the_old_answer_out(sc):
    def page(url, _h):
        sc.clear()
        return Resp(200, PAGE, {})

    sc.fake.routes["soundcloud.com/"] = page
    assert sc._client_id() == CID  # the caller still gets it
    assert sc._cid is None  # but it isn't remembered past the clear


# ---- search / info / art ----

def test_search_returns_only_full_playable_tracks(sc):
    hits = sc.search("Flume Never Be Like You", 10)
    assert [t["id"] for t in hits] == ["sc:242136202", "sc:312132953"]
    t = hits[0]
    assert (t["title"], t["channel"], t["duration"], t["source"], t["codec"], t["album"], t["isrc"]) == \
        ("Never Be Like You feat. Kai", "Flume", 25, "sc", "aac", "Skin", "AUFF61500123")
    assert t["thumb"].endswith("-t300x300.jpg") and t["art"].endswith("-t500x500.jpg")
    q = parse_qs(urlsplit(sc.fake.hits("/search/tracks")[0][0]).query)
    assert q["q"] == ["Flume Never Be Like You"] and q["access"] == ["playable"] and q["client_id"] == [CID]
    assert sc.search("x", 1) == hits[:1]


def test_search_answer_without_collection_is_unavailable(sc):
    sc.fake.routes["api-v2.soundcloud.com/search/tracks"] = as_json({"oops": 1})
    with pytest.raises(Unavailable, match="collection"):
        sc.search("x", 5)


def test_info_and_art_work_cold_by_id(sc):
    assert sc.info("242136202") == {"title": "Never Be Like You feat. Kai", "artist": "Flume", "album": "Skin",
                                    "art": "https://i1.sndcdn.com/artworks-000143264206-mtz96c-t500x500.jpg",
                                    "duration": 25, "isrc": "AUFF61500123"}
    assert sc.art("242136202", 60) == ("redirect", "https://i1.sndcdn.com/artworks-000143264206-mtz96c-t67x67.jpg")
    assert sc.art("242136202", 300)[1].endswith("-t300x300.jpg")
    assert len(sc.fake.hits("/tracks/242136202")) == 1  # remembered


def test_info_and_art_fail_quietly(sc):
    sc.fake.routes["api-v2.soundcloud.com/tracks/242136202"] = as_json({}, 404)
    assert sc.info("242136202") == {} and sc.art("242136202", 300) is None
    assert sc.info("not-an-id") == {} and not sc.fake.hits("not-an-id")


def test_art_only_from_soundcloud_images():
    assert soundcloud.art_url("https://evil.example/artworks-1-large.jpg") == ""
    assert soundcloud.art_url("http://i1.sndcdn.com/artworks-1-large.jpg") == "https://i1.sndcdn.com/artworks-1-t500x500.jpg"
    assert soundcloud.art_url("https://i1.sndcdn.com/artworks-1-large.jpg?x=1") == ""
    assert soundcloud.art_url(None) == ""


def test_track_cache_expires(sc, monkeypatch):
    now = [1000.0]
    monkeypatch.setattr(soundcloud.time, "monotonic", lambda: now[0])
    sc.track("242136202")
    sc.track("242136202")
    now[0] += soundcloud._TRACK_TTL + 1
    sc.track("242136202")
    assert len(sc.fake.hits("/tracks/242136202")) == 2


def test_wrong_track_in_answer_is_refused(sc):
    sc.fake.routes["api-v2.soundcloud.com/tracks/242136202"] = as_json(MP3_TRACK)
    with pytest.raises(Unavailable, match="another track"):
        sc.track("242136202")


# ---- resolve ----

def test_resolve_hands_on_a_validated_hls_playlist(sc):
    e = sc.resolve("242136202")
    assert e["protocol"] == "hls" and e["mime"] == soundcloud.HLS_MIME and e["ext"] == "m3u8"
    assert e["url"] == f"{CDN}/playlist.m3u8?{SIG}"
    assert e["hls_manifest"] == playlist().encode() and e["duration"] == 25.018 and e["segments"] == 3
    assert (e["codec"], e["bitrate"], e["encrypted"], e["expire"]) == ("aac", 160, False, 1792729337)
    assert e["mime"] not in ("audio/mp4", "audio/mpeg")  # never an audio file
    stream = sc.fake.hits("/stream/hls")[0]
    q = parse_qs(urlsplit(stream[0]).query)
    assert q == {"client_id": [CID], "track_authorization": ["eyJ0eXAiOiJKV1Qi.auth-1"]}
    assert not sc.fake.hits("445c3d94")  # 96k untouched once 160k validated


def test_resolve_progressive_file(sc):
    e = sc.resolve("312132953")
    assert e == {"url": MP3_FILE, "headers": {"User-Agent": soundcloud.BROWSER_UA}, "mime": "audio/mpeg",
                 "ext": "mp3", "duration": 121.689, "codec": "mp3", "bitrate": 128, "protocol": "progressive",
                 "expire": None}
    assert sc.fake.hits("cf-media.sndcdn.com")[0][1]["Range"] == "bytes=0-0"


@pytest.mark.parametrize("resp", [
    Resp(206, b"x", {"Content-Type": "audio/mpeg", "Content-Range": "bytes 0-0/480000"}),  # a 30 s file
    Resp(206, b"x", {"Content-Type": "text/html", "Content-Range": "bytes 0-0/1946852"}),
    Resp(200, b"x", {"Content-Type": "audio/mpeg"}),
    Resp(403, b"", {}),
])
def test_progressive_that_is_not_the_whole_file_is_refused(sc, resp):
    sc.fake.routes["cf-media.sndcdn.com/EJQB3PLAUfIT.128.mp3"] = resp
    with pytest.raises(Unavailable):
        sc.resolve("312132953")


def test_partial_160k_playlist_falls_back_to_96k(sc):
    sc.fake.routes[f"{CDN[8:]}/playlist.m3u8"] = m3u8(playlist(durations=("10", "10", "10")))
    e = sc.resolve("242136202")
    assert e["bitrate"] == 96 and "aac_96k" in e["url"]


def test_playlist_answered_as_html_or_audio_is_refused(sc):
    for resp in (Resp(200, playlist().encode(), {"Content-Type": "text/html"}),
                 Resp(200, b"\xff\xfb", {"Content-Type": "audio/mp4"})):
        sc.fake.routes[f"{CDN[8:]}/playlist.m3u8"] = resp
        sc.fake.routes[f"{CDN[8:].replace('aac_160k', 'aac_96k')}/playlist.m3u8"] = resp
        with pytest.raises(UnsupportedStream, match="playlist answered"):
            sc.resolve("242136202")


def test_previews_and_drm_never_resolve_or_fall_back_elsewhere(sc):
    for tid in ("1381164976", "1367286193"):
        with pytest.raises(Unavailable, match="no full stream"):
            sc.resolve(tid)
    assert not sc.fake.hits("/stream/") and not sc.fake.hits("/search/")


def test_stream_403_refreshes_client_id_and_track_once(sc):
    sc.fake.routes["a-v2.sndcdn.com/assets/55-4a15ee4f.js"] = [
        Resp(200, BUNDLE, {}), Resp(200, BUNDLE.replace(CID.encode(), CID2.encode()), {})]
    sc.fake.routes["api-v2.soundcloud.com/tracks/242136202"] = [
        as_json(TRACK), as_json({**TRACK, "track_authorization": "auth-2"})]
    key = "api-v2.soundcloud.com/media/soundcloud:tracks:242136202/e7447802-9fd9-4077-9696-849572c54ac8/stream/hls"

    def stream(url, _h):
        q = parse_qs(urlsplit(url).query)
        if q["client_id"] == [CID2] and q["track_authorization"] == ["auth-2"]:
            return as_json({"url": f"{CDN}/playlist.m3u8?{SIG}"})
        return as_json({}, 403)

    sc.fake.routes[key] = stream
    assert sc.resolve("242136202")["protocol"] == "hls"
    assert len(sc.fake.hits("/tracks/242136202")) == 2 and len(sc.fake.hits("e7447802-9fd9-4077-9696-849572c54ac8/stream")) == 2


def test_stream_403_twice_gives_up_after_one_refresh(sc):
    for path in list(sc.fake.routes):
        if "/stream/" in path:
            sc.fake.routes[path] = as_json({}, 403)
    with pytest.raises(Unavailable, match="twice"):
        sc.resolve("242136202")
    assert len(sc.fake.hits("/tracks/242136202")) == 2
    assert len(sc.fake.hits("://soundcloud.com/")) == 2  # the client_id was rediscovered once


def test_stream_json_pointing_off_the_cdn_is_refused(sc):
    for path in list(sc.fake.routes):
        if "/stream/hls" in path:
            sc.fake.routes[path] = as_json({"url": "https://evil.example/playlist.m3u8"})
    with pytest.raises(UnsupportedStream, match="off its CDN"):
        sc.resolve("242136202")
    assert not sc.fake.hits("evil.example")


def test_redirects_are_checked_before_they_are_followed(sc):
    other = "https://cf-hls-media.sndcdn.com/moved/playlist.m3u8?s=1"
    sc.fake.routes[f"{CDN[8:]}/playlist.m3u8"] = Resp(302, b"", {"Location": other})
    sc.fake.routes["cf-hls-media.sndcdn.com/moved/playlist.m3u8"] = m3u8(playlist())
    assert sc.resolve("242136202")["url"] == other
    sc.forget("242136202")
    sc.fake.routes[f"{CDN[8:]}/playlist.m3u8"] = Resp(302, b"", {"Location": "https://evil.example/p.m3u8"})
    sc.fake.routes[f"{CDN[8:].replace('aac_160k', 'aac_96k')}/playlist.m3u8"] = Resp(
        301, b"", {"Location": "http://playback.media-streaming.soundcloud.cloud/p.m3u8"})
    with pytest.raises(UnsupportedStream, match="redirected"):
        sc.resolve("242136202")
    assert not sc.fake.hits("evil.example") and not sc.fake.hits("http://")


def test_redirect_loops_are_bounded(sc):
    sc.fake.routes[f"{CDN[8:]}/playlist.m3u8"] = Resp(302, b"", {"Location": f"{CDN}/playlist.m3u8"})
    sc.fake.routes[f"{CDN[8:].replace('aac_160k', 'aac_96k')}/playlist.m3u8"] = Resp(
        302, b"", {"Location": f"{CDN}/playlist.m3u8"})
    with pytest.raises(Unavailable, match="too many"):
        sc.resolve("242136202")


def test_bodies_are_bounded(sc, monkeypatch):
    monkeypatch.setattr(soundcloud, "_MANIFEST_MAX", 500)
    with pytest.raises(Unavailable, match="too large"):
        sc.resolve("242136202")


def test_5xx_and_dropped_connections_retry_once(sc):
    sc.fake.routes["api-v2.soundcloud.com/tracks/242136202"] = [as_json({}, 503), as_json(TRACK)]
    assert sc.track("242136202")["id"] == "242136202"
    calls = []

    def drop(url, _h):
        calls.append(url)
        raise requests.ConnectionError("reset")

    sc.fake.routes["api-v2.soundcloud.com/tracks/312132953"] = drop
    with pytest.raises(Unavailable, match="didn't answer"):
        sc.track("312132953")
    assert len(calls) == 2


def test_non_numeric_ids_never_reach_the_network(sc):
    for bad in ("abc", "0123", "1/../2", "", "1" * 21):
        with pytest.raises(Unavailable, match="Not a SoundCloud track id"):
            sc.resolve(bad)
    assert not sc.fake.hits("/tracks/")


def test_forget_during_a_lookup_keeps_the_stale_answer_out(sc):
    def track(url, _h):
        sc.forget("242136202")
        return as_json(TRACK)

    sc.fake.routes["api-v2.soundcloud.com/tracks/242136202"] = track
    assert sc.track("242136202")["id"] == "242136202"
    assert "242136202" not in sc._tracks


def test_forget_makes_resolve_look_the_track_up_again(sc):
    sc.resolve("242136202")
    sc.forget("242136202")
    sc.resolve("242136202")
    assert len(sc.fake.hits("/tracks/242136202")) == 2


def test_concurrent_resolves_discover_the_client_id_once(sc):
    out, errors = [], []

    def run():
        try:
            out.append(sc.resolve("242136202")["protocol"])
        except Exception as e:  # pragma: no cover - reported below
            errors.append(e)

    threads = [threading.Thread(target=run) for _ in range(6)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert not errors and out == ["hls"] * 6
    assert len(sc.fake.hits("://soundcloud.com/")) == 1


def test_usable_needs_hls_signatures_to_outlive_the_track(sc, monkeypatch):
    monkeypatch.setattr(soundcloud.time, "time", lambda: 1792729337 - 1000)
    assert sc.usable("1", {"protocol": "hls", "expire": 1792729337, "duration": 500})
    assert not sc.usable("1", {"protocol": "hls", "expire": 1792729337, "duration": 950})
    assert sc.usable("1", {"protocol": "progressive", "expire": 1792729337, "duration": 5000})
    assert not sc.usable("1", {"protocol": "progressive", "expire": 1792729337 - 990, "duration": 5})
    assert not sc.usable("1", {"url": "x"})  # an entry must say which kind of stream it is


# ---- gates, ids, lifetimes and error text ----

def test_disabled_source_never_answers_from_its_track_cache(sc, monkeypatch):
    sc.search("x", 5)
    assert sc.info("242136202")["title"]
    monkeypatch.setattr(sc, "enabled", lambda: False)
    n = len(sc.fake.calls)
    assert sc.info("242136202") == {} and sc.art("242136202", 300) is None
    with pytest.raises(Unavailable, match="off"):
        sc.track("242136202")
    for entry in ({"protocol": "hls", "hls_manifest": b"#EXTM3U", "duration": 200, "expire": None},
                  {"protocol": "hls", "duration": 20, "expire": 1792729337},
                  {"protocol": "progressive", "duration": 20, "expire": None}):
        assert not sc.usable("242136202", entry)
    assert len(sc.fake.calls) == n


@pytest.mark.parametrize("bad", ["242136202\n", "2\u0664\u0662", "２４２", " 242136202", "0", "1" * 21, None, 242136202])
def test_non_canonical_ids_are_refused_before_the_cache_the_network_and_the_hook(sc, bad):
    meta = soundcloud.parse_track(TRACK)
    if isinstance(bad, str):
        sc._tracks[bad] = (meta, soundcloud.time.monotonic())  # as if it had been remembered under that id
    with pytest.raises(Unavailable, match="Not a SoundCloud track id"):
        sc.track(bad)
    with pytest.raises(Unavailable, match="Not a SoundCloud track id"):
        sc.resolve(bad)
    assert sc.info(bad) == {}
    assert not sc.usable(bad, {"protocol": "progressive", "duration": 20, "expire": None})
    assert sc.fake.calls == []


@pytest.mark.parametrize("tid", ["242136202\n", "2\u0664\u0662", " 1", True])
def test_parse_track_wants_a_canonical_ascii_id(tid):
    assert soundcloud.parse_track({**TRACK, "id": tid}) is None


def test_stream_paths_want_a_canonical_ascii_track_id():
    tc = transcoding("aac_160k", "hls", AAC, "e7447802-9fd9-4077-9696-849572c54ac8")
    assert soundcloud._candidate(tc, "242136202", 25019)
    tc["url"] = tc["url"].replace("242136202", "2\u0664\u0662")
    assert soundcloud._candidate(tc, "2\u0664\u0662", 25019) is None


@pytest.mark.parametrize("entry", [
    {"url": "x"},
    {"protocol": "dash", "expire": None, "duration": 20},
    {"protocol": None, "expire": None},
    {"protocol": "progressive", "expire": "1792729337", "duration": 20},
    {"protocol": "progressive", "expire": True, "duration": 20},
    {"protocol": "progressive", "expire": float("nan"), "duration": 20},
    {"protocol": "hls", "expire": None, "duration": 20},  # an HLS stream whose signatures' lifetime isn't known
    {"protocol": "hls", "expire": 1792729337, "duration": None},
    {"protocol": "hls", "expire": 1792729337, "duration": "20"},
    "not an entry",
    None,
])
def test_usable_fails_closed_on_malformed_entries(sc, entry):
    assert not sc.usable("242136202", entry)


def test_usable_keeps_a_progressive_file_without_expiry_for_the_streamer_ttl(sc):
    assert sc.usable("242136202", {"protocol": "progressive", "duration": 20, "expire": None})
    assert sc.usable("242136202", {"protocol": "hls", "duration": 20, "expire": 1792729337})


@pytest.mark.parametrize("meanwhile", ["clear", "off"])
def test_failed_discovery_that_cleared_meanwhile_leaves_no_cooldown(sc, monkeypatch, meanwhile):
    def fail_late():
        if meanwhile == "clear":
            sc.clear()
        else:
            monkeypatch.setattr(sc, "enabled", lambda: False)
        raise Unavailable("fixture discovery failure")

    monkeypatch.setattr(soundcloud, "discover_client_id", fail_late)
    with pytest.raises(Unavailable, match="fixture"):
        sc._client_id()
    assert sc._cid_retry_at == 0.0
    monkeypatch.setattr(sc, "enabled", lambda: True)
    monkeypatch.setattr(soundcloud, "discover_client_id", lambda: CID)
    assert sc._client_id() == CID  # tried again at once, not "a moment ago"


def test_switching_off_during_discovery_stops_before_the_api(sc, monkeypatch):
    def page(url, _h):
        monkeypatch.setattr(sc, "enabled", lambda: False)
        return Resp(200, PAGE, {})

    sc.fake.routes["soundcloud.com/"] = page
    with pytest.raises(Unavailable, match="off"):
        sc.track("242136202")
    assert not sc.fake.hits("api-v2") and sc._cid is None


def test_hls_whose_signatures_end_before_the_track_is_refused_at_resolve(sc, monkeypatch):
    monkeypatch.setattr(soundcloud.time, "time", lambda: 1792729337 - 80)  # 25 s track, 60 s margin
    with pytest.raises(UnsupportedStream, match="expire before"):
        sc.resolve("242136202")
    assert sc.fake.hits("aac_96k")  # the other playlist was tried too (and is signed the same)


def test_hls_without_a_known_signature_expiry_is_refused_at_resolve(sc):
    for preset in ("aac_160k", "aac_96k"):
        base = CDN.replace("aac_160k", preset)
        sc.fake.routes[f"{base[8:]}/playlist.m3u8"] = m3u8(playlist(base=base, query="Signature=abc&Key-Pair-Id=k"))
    with pytest.raises(UnsupportedStream, match="no known signature expiry"):
        sc.resolve("242136202")


def test_a_track_longer_than_its_hls_signatures_is_not_handed_on(sc):
    hours = 3 * 3600  # within _MAX_HLS_DURATION, but signed for ~2 h like every real playlist
    long_track = {**copy.deepcopy(TRACK), "duration": hours * 1000, "full_duration": hours * 1000}
    for tc in long_track["media"]["transcodings"]:
        tc["duration"] = hours * 1000
    sc.fake.routes["api-v2.soundcloud.com/tracks/242136202"] = as_json(long_track)
    for preset in ("aac_160k", "aac_96k"):
        base = CDN.replace("aac_160k", preset)
        sc.fake.routes[f"{base[8:]}/playlist.m3u8"] = m3u8(playlist(durations=("10",) * (hours // 10), base=base))
    with pytest.raises(UnsupportedStream, match="expire before"):
        sc.resolve("242136202")


@pytest.mark.parametrize("url", ["https://[::1/a.m4s", "//[bad/a.m4s", "http://[x"])
def test_malformed_relative_urls_are_refused_not_raised(url):
    assert soundcloud.checked_url(url, soundcloud._HLS_HOST, base=f"{CDN}/playlist.m3u8?{SIG}") is None
    assert soundcloud.checked_url("a.m4s", soundcloud._HLS_HOST, base="https://[broken") is None
    with pytest.raises(UnsupportedStream, match="off SoundCloud's CDN"):
        soundcloud.normalize_media_playlist(playlist().replace(f"{CDN}/data001.m4s?{SIG}", url), CDN + "/p.m3u8")


SECRET = "SECRET-auth-4711"


@pytest.mark.parametrize("error", [requests.ConnectionError, requests.Timeout,
                                   requests.exceptions.ContentDecodingError, requests.exceptions.InvalidURL])
def test_network_errors_never_echo_urls_or_tokens(sc, caplog, error):
    def drop(url, _h):
        raise error(f"HTTPSConnectionPool(host='cf-media.sndcdn.com'): Max retries exceeded with url: "
                    f"{url}&track_authorization={SECRET}&Signature={SECRET}")

    sc.fake.routes["api-v2.soundcloud.com/media/soundcloud:tracks:312132953/aaaa-2/stream/progressive"] = drop
    caplog.set_level("DEBUG")
    with pytest.raises(Unavailable) as raised:
        sc.resolve("312132953")
    e = raised.value
    assert error.__name__ in str(e)
    for text in (str(e), repr(e), caplog.text):
        assert SECRET not in text and CID not in text and "client_id" not in text
    assert e.__cause__ is None and e.__suppress_context__ or e.__context__ is None
