"""JioSaavn (sources/jiosaavn.py), offline: a fake session answers api.php and the CDN.

The payloads are trimmed copies of real api.php answers (search.getResults / song.getDetails, api_version 4,
2026-10-22); ENCRYPTED is a real `encrypted_media_url`, and MEDIA what it decrypts to (checked with openssl).
"""
import copy
import shutil
import subprocess

import mutagen
import pytest
import requests
from Cryptodome.Cipher import DES
from Cryptodome.Util.Padding import pad

import app
import downloader
import history
import sources
import streamer
from sources import jiosaavn
from test_downloader import FakeYDL, keep_dir  # noqa: F401  (fixture)

ENCRYPTED = "ID2ieOjCrwfgWvL5sXl4B1ImC5QfbsDyryhkSYK5IH2E7FCO52VR6yhNbcEbes5iCcja4+W8xhE0SwtCJToN4Bw7tS9a8Gtq"
MEDIA = "https://aac.saavncdn.com/871/c2febd353f3a076a406fa37510f31f9f_96.mp4"
ART = "https://c.saavncdn.com/871/Brahmastra-Original-Motion-Picture-Soundtrack-Hindi-2022-20221006155213-150x150.jpg"


def encrypt(url):
    from base64 import b64encode
    return b64encode(DES.new(b"38346591", DES.MODE_ECB).encrypt(pad(url.encode(), 8))).decode()


SONG = {
    "id": "rjkrTnma", "title": "Kesariya", "subtitle": "Pritam, Arijit Singh, Amitabh Bhattacharya - Brahmastra",
    "type": "song", "perma_url": "https://www.jiosaavn.com/song/kesariya/AgIAQyBeWlI", "image": ART,
    "language": "hindi", "year": "2022", "explicit_content": "0",
    "more_info": {
        "music": "Pritam", "album_id": "38845390", "album": "Brahmastra", "320kbps": "true",
        "encrypted_media_url": ENCRYPTED, "duration": "268",
        "rights": {"code": "1", "cacheable": "true", "delete_cached_object": "false", "reason": "Pro Only"},
        "artistMap": {"primary_artists": [{"id": "456323", "name": "Pritam", "role": "primary_artists"},
                                          {"id": "459320", "name": "Arijit Singh", "role": "primary_artists"}],
                      "featured_artists": [], "artists": []},
    },
}
SECOND = {
    "id": "Ab_9-xYz", "title": "Tum &quot;Hi&quot; Ho", "type": "song", "explicit_content": "1",
    "image": "http://c.saavncdn.com/430/Aashiqui-2-Hindi-2013-50x50.jpg",
    "more_info": {"album": "Aashiqui 2", "duration": "262", "320kbps": "false", "isrc": "in-z03-13-00012",
                  "encrypted_media_url": encrypt("http://aac.saavncdn.com/430/5c8a8f0b4b3e2a1d_96.mp4"),
                  "artistMap": {"primary_artists": [{"name": "Arijit Singh"}], "featured_artists": [{"name": "Arijit Singh"}]}},
}
SEARCH = {"total": 4, "start": 1, "results": [
    SONG, SECOND,
    {"id": "38845390", "title": "Brahmastra", "type": "album"},
    {"id": "NoMedia1", "title": "No stream", "type": "song", "more_info": {"duration": "200"}},
]}
DETAILS = {"songs": [SONG], "modules": {}}


class Resp:
    def __init__(self, status=200, body=b"", headers=None):
        self.status_code, self.body, self.headers = status, body, headers or {}

    def iter_content(self, _size):
        for i in range(0, len(self.body), 1000):
            yield self.body[i:i + 1000]

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def as_json(obj):
    import json
    return Resp(200, json.dumps(obj).encode(), {"Content-Type": "application/json"})


class FakeSession:
    """api.php answers by `__call`; the CDN by file URL (`files`: url -> size, or a Resp)."""

    def __init__(self, api=None, files=None):
        self.api = api or {}
        self.files = files or {}
        self.calls = []

    def get(self, url, params=None, headers=None, timeout=None, stream=None, allow_redirects=True):
        self.calls.append({"url": url, "params": params, "headers": headers, "allow_redirects": allow_redirects,
                           "timeout": timeout})
        if url == jiosaavn.API:
            answer = self.api.get(params["__call"])
            if isinstance(answer, list):
                answer = answer.pop(0)
            if isinstance(answer, BaseException):
                raise answer
            return answer if isinstance(answer, Resp) else as_json(answer) if answer is not None else Resp(404)
        got = self.files.get(url)
        if isinstance(got, BaseException):
            raise got
        if isinstance(got, Resp):
            return got
        if got is None:
            return Resp(404, b"<HTML>Not Found</HTML>", {"Content-Type": "text/html"})
        return Resp(206, b"\0", {"Content-Type": "audio/mp4", "Content-Range": f"bytes 0-0/{got}"})


@pytest.fixture
def js(monkeypatch):
    src = jiosaavn.JioSaavn()
    monkeypatch.setitem(sources.SOURCES, "js", src)
    fake = FakeSession({"search.getResults": copy.deepcopy(SEARCH), "song.getDetails": copy.deepcopy(DETAILS)})
    monkeypatch.setattr(jiosaavn, "_session", fake)
    src.fake = fake
    for tid in ("js:rjkrTnma", "js:Ab_9-xYz"):
        streamer._invalidate(tid)
    yield src
    for tid in ("js:rjkrTnma", "js:Ab_9-xYz"):
        streamer._invalidate(tid)


def at(kbps, url=MEDIA):
    return url.replace("_96.mp4", f"_{kbps}.mp4")


# ---------- decryption and URL checks ----------

def test_des_known_answer():
    # FIPS 81 / the classic DES example: key 133457799BBCDFF1, 0123456789ABCDEF -> 85E813540F0AB405.
    cipher = DES.new(bytes.fromhex("133457799BBCDFF1"), DES.MODE_ECB)
    assert cipher.encrypt(bytes.fromhex("0123456789ABCDEF")).hex().upper() == "85E813540F0AB405"


def test_real_encrypted_media_url_decrypts_to_the_aac_file():
    assert jiosaavn.media_url(ENCRYPTED) == MEDIA


@pytest.mark.parametrize("url, want", [
    ("http://aac.saavncdn.com/1/abc_96.mp4", "https://aac.saavncdn.com/1/abc_96.mp4"),
    ("https://preview.saavncdn.com/871/c2febd353f3a076a406fa37510f31f9f_96_p.mp4", None),  # the 30 s preview
    ("https://aac.saavncdn.com/871/c2febd353f3a076a406fa37510f31f9f_96_p.mp4", None),
    ("https://aac.saavncdn.com.evil.test/1/abc_96.mp4", None),
    ("https://evil.test/aac.saavncdn.com/1/abc_96.mp4", None),
    ("https://user@aac.saavncdn.com/1/abc_96.mp4", None),
    ("https://aac.saavncdn.com:8443/1/abc_96.mp4", None),
    ("https://aac.saavncdn.com/1/abc_96.mp4?x=1", None),
    ("https://aac.saavncdn.com/../abc_96.mp4", None),
    ("https://aac.saavncdn.com/1/abc.mp3", None),
    ("ftp://aac.saavncdn.com/1/abc_96.mp4", None),
])
def test_media_url_host_and_shape(url, want):
    assert jiosaavn.media_url(encrypt(url)) == want


@pytest.mark.parametrize("bad", ["", None, 42, "not base64!", "QUJD", "A" * 2000, ENCRYPTED[:-4] + "AAAA"])
def test_media_url_rejects_garbage(bad):
    assert jiosaavn.media_url(bad) is None


def test_bad_padding_is_rejected():
    raw = DES.new(b"38346591", DES.MODE_ECB).encrypt(b"https://aac.saavncdn.com/1/abc_96.mp4\x00\x00\x09")
    from base64 import b64encode
    assert jiosaavn.media_url(b64encode(raw).decode()) is None


def test_artwork_urls():
    assert jiosaavn._art(ART) == ART.replace("150x150", "500x500")
    assert jiosaavn._art(ART, 120) == ART
    assert jiosaavn._art("http://c.saavncdn.com/430/Aashiqui-2-Hindi-2013-50x50.jpg", 150) == \
        "https://c.saavncdn.com/430/Aashiqui-2-Hindi-2013-150x150.jpg"
    assert jiosaavn._art("https://c.saavncdn.com/artists/Arijit_Singh_150x150.jpg") == \
        "https://c.saavncdn.com/artists/Arijit_Singh_500x500.jpg"
    for bad in ("https://evil.test/x-150x150.jpg", "https://c.saavncdn.com:81/x.jpg", "javascript:alert(1)", None):
        assert jiosaavn._art(bad) == ""


# ---------- search ----------

def test_search_returns_full_stream_songs(js):
    got = js.search("kesariya", 10)
    assert [t["id"] for t in got] == ["js:rjkrTnma", "js:Ab_9-xYz"]  # the album and the song without media skipped
    first, second = got
    assert first == {"id": "js:rjkrTnma", "title": "Kesariya", "channel": "Pritam, Arijit Singh", "duration": 268,
                     "thumb": ART, "art": ART.replace("150x150", "500x500"), "source": "js", "codec": "aac",
                     "album": "Brahmastra"}
    assert second["title"] == 'Tum "Hi" Ho' and second["channel"] == "Arijit Singh"
    assert second["explicit"] is True and second["isrc"] == "INZ031300012"
    call = js.fake.calls[0]
    assert call["params"] == {"__call": "search.getResults", "q": "kesariya", "p": "1", "n": "10", "_format": "json",
                              "_marker": "0", "api_version": "4", "ctx": "web6dot0"}
    assert call["allow_redirects"] is False and call["timeout"] == jiosaavn._TIMEOUT
    assert "Cookie" not in call["headers"]


def test_search_keeps_to_the_limit_whatever_the_page_size(js):
    assert [t["id"] for t in js.search("kesariya", 1)] == ["js:rjkrTnma"]
    assert js.fake.calls[0]["params"]["n"] == "1"


def test_search_empty_and_malformed(js):
    js.fake.api["search.getResults"] = {"total": 0, "start": 1, "results": []}
    assert js.search("zzzz", 10) == []
    js.fake.api["search.getResults"] = {"error": "nope"}
    with pytest.raises(jiosaavn.Unavailable):
        js.search("x", 10)
    js.fake.api["search.getResults"] = Resp(200, b"<html>maintenance</html>")
    with pytest.raises(jiosaavn.Unavailable, match="isn't JSON"):
        js.search("x", 10)
    js.fake.api["search.getResults"] = Resp(200, b"[" + b" " * (jiosaavn._BODY_MAX + 10) + b"]")
    with pytest.raises(jiosaavn.Unavailable, match="too large"):
        js.search("x", 10)


def test_search_retries_once_on_5xx_and_timeouts_but_never_on_4xx(js):
    js.fake.api["search.getResults"] = [Resp(503), copy.deepcopy(SEARCH)]
    assert len(js.search("x", 10)) == 2
    js.fake.api["search.getResults"] = [Resp(502), Resp(500)]
    with pytest.raises(jiosaavn.Unavailable, match="500"):
        js.search("x", 10)
    js.fake.api["search.getResults"] = [requests.exceptions.ChunkedEncodingError("IncompleteRead"), copy.deepcopy(SEARCH)]
    assert len(js.search("x", 10)) == 2
    js.fake.api["search.getResults"] = [requests.Timeout("read timed out"), requests.Timeout("read timed out")]
    with pytest.raises(requests.Timeout):
        js.search("x", 10)
    js.fake.calls.clear()
    js.fake.api["search.getResults"] = [Resp(403), copy.deepcopy(SEARCH)]
    with pytest.raises(jiosaavn.Unavailable, match="403"):
        js.search("x", 10)
    assert len(js.fake.calls) == 1


def test_api_search_with_the_source(js):
    c = app.app.test_client()
    r = c.get("/api/search?q=kesariya&src=js")
    assert r.status_code == 200
    body = r.get_json()
    assert [t["id"] for t in body] == ["js:rjkrTnma", "js:Ab_9-xYz"] and body[0]["source"] == "js"
    js.fake.api["search.getResults"] = [requests.ConnectionError("Connection refused")] * 2
    r = c.get("/api/search?q=other&src=js")
    assert r.status_code == 502 and r.get_json()["block"] == "NETWORK"


# ---------- resolve ----------

def test_resolve_takes_the_best_full_file(js):
    js.fake.files = {at(320): 10753516, at(160): 5458292, MEDIA: 3283518}
    entry = js.resolve("rjkrTnma")
    assert entry == {"url": at(320), "headers": {"User-Agent": jiosaavn.BROWSER_UA}, "mime": "audio/mp4",
                     "ext": "m4a", "duration": 268, "codec": "aac", "bitrate": 320}
    probe = js.fake.calls[-1]
    assert probe["headers"]["Range"] == "bytes=0-0" and probe["allow_redirects"] is False
    # Nothing searched first: the song was looked up by id.
    assert js.fake.calls[0]["params"]["__call"] == "song.getDetails" and js.fake.calls[0]["params"]["pids"] == "rjkrTnma"


def test_resolve_never_takes_a_preview_sized_file(js):
    js.fake.files = {at(320): 30 * 40000, at(160): 5458292}  # the 320 kbps file is only 30 s long
    assert js.resolve("rjkrTnma")["url"] == at(160)


def test_resolve_skips_320_when_the_song_has_none_and_falls_back(js):
    js.search("x", 10)
    second = "https://aac.saavncdn.com/430/5c8a8f0b4b3e2a1d"
    js.fake.files = {f"{second}_320.mp4": 10_000_000, f"{second}_96.mp4": 3_200_000}
    js.fake.calls.clear()
    assert js.resolve("Ab_9-xYz")["url"] == f"{second}_96.mp4"  # no 160, never asks for 320
    assert [c["url"] for c in js.fake.calls] == [f"{second}_160.mp4", f"{second}_96.mp4"]
    js.fake.calls.clear()
    js.resolve("Ab_9-xYz")
    assert [c["url"] for c in js.fake.calls] == [f"{second}_96.mp4"]  # the bitrate that worked goes first
    js.forget("Ab_9-xYz")
    js.fake.api["song.getDetails"] = {"songs": [SECOND]}
    js.fake.calls.clear()
    js.resolve("Ab_9-xYz")
    assert [c["url"] for c in js.fake.calls][1:] == [f"{second}_160.mp4", f"{second}_96.mp4"]  # details again, then probes


def test_forget_looks_the_song_up_again_for_a_moved_file(js):
    js.search("x", 10)  # remembers the old media URL
    js.fake.files = {at(320): 10753516}
    assert js.resolve("rjkrTnma")["url"] == at(320)
    moved = "https://aac.saavncdn.com/999/0123456789abcdef_96.mp4"
    js.fake.files = {at(320, moved): 10753516}  # the old file is gone (404)
    js.fake.api["song.getDetails"] = {"songs": [{**SONG, "more_info": {**SONG["more_info"],
                                                                        "encrypted_media_url": encrypt(moved)}}]}
    with pytest.raises(jiosaavn.Unavailable):
        js.resolve("rjkrTnma")  # still the remembered (stale) details
    js.forget("rjkrTnma")
    js.fake.calls.clear()
    assert js.resolve("rjkrTnma")["url"] == at(320, moved)
    assert js.fake.calls[0]["params"]["__call"] == "song.getDetails"



def _gated_get(monkeypatch, first):
    """jiosaavn._get whose first call blocks until released and answers `first`; later calls get DETAILS with
    the moved file. Returns (started, release)."""
    import threading
    moved = encrypt("https://aac.saavncdn.com/999/0123456789abcdef_96.mp4")
    fresh = {"songs": [{**SONG, "more_info": {**SONG["more_info"], "encrypted_media_url": moved}}]}
    started, release, calls = threading.Event(), threading.Event(), []

    def get(params):
        calls.append(params["__call"])
        if len(calls) == 1:
            started.set()
            assert release.wait(5)
            return copy.deepcopy(first)
        return copy.deepcopy(fresh)

    monkeypatch.setattr(jiosaavn, "_get", get)
    return started, release


def _late(fn):
    import threading
    out = {}
    t = threading.Thread(target=lambda: out.update(result=fn()))
    t.start()
    return t, out


@pytest.mark.parametrize("old_call", ["song", "search"])
def test_a_lookup_from_before_forget_never_overwrites_the_fresh_details(js, monkeypatch, old_call):
    started, release = _gated_get(monkeypatch, DETAILS if old_call == "song" else SEARCH)
    t, out = _late(lambda: js.song("rjkrTnma") if old_call == "song" else js.search("x", 10))
    assert started.wait(5)  # the cold lookup is in flight with the old media URL
    js.forget("rjkrTnma")
    assert "/999/" in js.song("rjkrTnma")["media"]  # a fresh lookup remembers the moved file
    release.set()
    t.join(5)
    assert not t.is_alive() and out["result"]  # the late caller still gets its own answer...
    assert "/999/" in js.song("rjkrTnma")["media"]  # ...but the cache keeps the fresh details


def test_a_resolve_from_before_forget_never_puts_back_its_bitrate(js, monkeypatch):
    import threading
    js.search("x", 10)
    probing, release = threading.Event(), threading.Event()
    real = js._probe

    def probe(url):
        if url == at(320):
            probing.set()
            assert release.wait(5)
            return 10753516
        return real(url)

    monkeypatch.setattr(js, "_probe", probe)
    t, out = _late(lambda: js.resolve("rjkrTnma"))
    assert probing.wait(5)
    js.forget("rjkrTnma")
    release.set()
    t.join(5)
    assert not t.is_alive() and out["result"]["bitrate"] == 320
    assert "rjkrTnma" not in js._bitrate


def test_bitrate_hints_stay_bounded(js, monkeypatch):
    monkeypatch.setattr(jiosaavn, "_MAX_REMEMBERED", 2)
    js.fake.files = {at(320): 10753516}
    js._bitrate.update({"a": "96", "b": "160"})
    js.resolve("rjkrTnma")
    assert js._bitrate == {"rjkrTnma": "320"}

def test_resolve_refuses_what_isnt_audio(js):
    js.fake.files = {at(320): Resp(200, b"x" * 100, {"Content-Type": "audio/mp4"}),  # Range ignored
                     at(160): Resp(206, b"<", {"Content-Type": "text/html", "Content-Range": "bytes 0-0/9000000"}),
                     MEDIA: requests.ConnectionError("reset")}
    with pytest.raises(jiosaavn.Unavailable, match="no full stream"):
        js.resolve("rjkrTnma")


def test_unknown_and_invalid_ids(js):
    js.fake.api["song.getDetails"] = {"songs": []}
    with pytest.raises(jiosaavn.Unavailable):
        js.resolve("zzzzzzzz")
    with pytest.raises(jiosaavn.Unavailable, match="id"):
        js.song("../etc")
    assert js.info("zzzzzzzz") == {}
    assert js.art("zzzzzzzz", 500) is None
    js.fake.api["song.getDetails"] = {"songs": [{**SONG, "id": "other123"}]}  # an answer for another song
    with pytest.raises(jiosaavn.Unavailable):
        js.song("rjkrTnmb")


# ---------- cold metadata, art ----------

def test_info_and_art_work_cold_after_a_restart(js, monkeypatch):
    fresh = jiosaavn.JioSaavn()  # nothing remembered, as after a restart
    monkeypatch.setitem(sources.SOURCES, "js", fresh)
    assert fresh.info("rjkrTnma") == {"title": "Kesariya", "artist": "Pritam, Arijit Singh", "album": "Brahmastra",
                                      "art": ART.replace("150x150", "500x500"), "duration": 268, "isrc": ""}
    assert fresh.art("rjkrTnma", 1000) == ("redirect", ART.replace("150x150", "500x500"))
    assert sum(c["params"]["__call"] == "song.getDetails" for c in js.fake.calls) == 1  # remembered after one lookup
    r = app.app.test_client().get("/api/art/js:rjkrTnma?size=544")
    assert r.status_code == 302 and r.headers["Location"] == ART.replace("150x150", "500x500")


def test_api_errors_stay_this_sources_own(js):
    js.fake.api["song.getDetails"] = [requests.ConnectionError("refused")] * 2
    r = app.app.test_client().get("/api/stream/js:rjkrTnma")
    assert r.status_code == 502
    assert r.get_json()["block"] == "NETWORK"
    assert not any("youtube" in c["url"] or "googlevideo" in c["url"] for c in js.fake.calls)


# ---------- the stream proxy (existing Range path) ----------

def test_stream_proxy_serves_ranges_of_the_resolved_file(js, monkeypatch):
    data = bytes(range(256)) * 200
    js.fake.files = {at(320): len(data) * 1000}  # big enough for 268 s at the probe
    opened = []

    def open_(entry, rng=None):
        opened.append((entry["url"], rng))
        a, _, b = rng.split("=")[1].partition("-")
        a, b = int(a), min(int(b) if b else len(data) - 1, len(data) - 1)
        up = Resp(206, data[a:b + 1], {"Content-Type": "audio/mp4", "Content-Length": str(b - a + 1),
                                        "Content-Range": f"bytes {a}-{b}/{len(data)}"})
        up.close = lambda: None
        return up, 0

    monkeypatch.setattr(streamer, "_open", open_)
    r = app.app.test_client().get("/api/stream/js:rjkrTnma", headers={"Range": "bytes=100-499"})
    assert r.status_code == 206 and r.data == data[100:500]
    assert r.headers["Content-Range"] == f"bytes 100-499/{len(data)}"
    assert all(url == at(320) for url, _ in opened)
    info = app.app.test_client().get("/api/stream/js:rjkrTnma/info").get_json()
    assert info["source"] == "js" and info["stream"]["codec"] == "aac" and info["stream"]["bitrate"] == 320


# ---------- keep: the generic path with the resolved full file ----------

@pytest.mark.skipif(not shutil.which("ffmpeg"), reason="needs ffmpeg")
def test_keep_downloads_converts_and_tags_the_full_file(js, keep_dir, monkeypatch, tmp_path):  # noqa: F811
    src = tmp_path / "song.m4a"
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=3",
                    "-c:a", "aac", "-b:a", "96k", str(src)], check=True)
    data = src.read_bytes()
    song = {**copy.deepcopy(SONG)}
    song["more_info"]["duration"] = "3"
    js.fake.api["song.getDetails"] = {"songs": [song]}
    js.fake.files = {at(320): len(data)}

    class Cdn:
        def get(self, url, headers=None, stream=None, timeout=None):
            assert url == at(320)
            r = Resp(200, data, {"Content-Type": "audio/mp4", "Content-Length": str(len(data))})
            r.raise_for_status = lambda: None
            r.close = lambda: None
            return r

    monkeypatch.setattr(downloader.streamer, "session", Cdn())
    monkeypatch.setattr(downloader, "_cover_bytes", lambda src, native: (None, None))
    job = downloader._new_job("js:rjkrTnma", "Kesariya", "Pritam")
    downloader._run_generic(job)
    kept = history.get("js:rjkrTnma")
    assert kept and kept["file"].endswith(".opus") and job["status"] != "error"
    tags = mutagen.File(kept["file"])
    assert tags.mime[0] == "audio/ogg" and 2.5 < tags.info.length < 3.5  # the whole 3 s file, as Opus
    assert tags["title"] == ["Kesariya"] and tags["artist"] == ["Pritam, Arijit Singh"]
    assert tags["album"] == ["Brahmastra"]
