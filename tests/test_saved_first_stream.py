"""A kept song plays from the file Reef saved before anything else: `GET /api/stream/<id>?saved=<kept id>` answers the
saved file itself (Range / 206 / 416, no-store) without asking Navidrome or the provider, and when that file is gone
it answers the id in the path exactly as before (its Navidrome copy, else its provider). The query is opt-in: a
client that leaves it out, or an older server that ignores it, gets what the path names. Nothing is stored on the
phone; the server only reads what it already saved."""
from pathlib import Path

import pytest
import requests
from flask import Response

import app
import config
import downloader
import history
import navidrome
import settings
import sources
import streamer

YT = "dQw4w9WgXcQ"
OTHER = "aaaaaaaaaaa"
DATA = bytes(range(256)) * 20


@pytest.fixture
def client(monkeypatch, tmp_path):
    for name in ("SETTINGS_FILE", "MATCHES_FILE", "LIKES_FILE", "PLAYLISTS_FILE", "LISTENS_FILE", "LYRICS_FILE",
                 "ALIASES_FILE", "BLOCKLIST_FILE"):
        monkeypatch.setattr(config, name, tmp_path / f"{name.lower()}.json")
    (tmp_path / "Reef").mkdir()
    monkeypatch.setattr(downloader, "DOWNLOAD_DIR", tmp_path / "Reef")
    monkeypatch.setattr(config, "FAKE_WALL", False)
    app._lookup_misses.clear()
    history._file.save([])

    def no_network(self, method, url, *a, **k):
        raise AssertionError(f"asked the network for {url}")
    monkeypatch.setattr(requests.Session, "request", no_network)
    yield app.app.test_client()
    history._file.save([])


@pytest.fixture
def proxied(monkeypatch):
    """Every id the stream proxy was asked for (provider or Navidrome); it answers a marker body."""
    asked = []

    def proxy(track_id, fresh=None):
        asked.append(track_id)
        return Response(b"proxied:" + track_id.encode(), mimetype="audio/mp4")
    monkeypatch.setattr(streamer, "proxy", proxy)
    return asked


@pytest.fixture
def library(monkeypatch):
    """Navidrome configured (so `nd:` ids stream); no lookups by name."""
    monkeypatch.setattr(navidrome, "NAVIDROME_USER", "u")
    monkeypatch.setattr(navidrome, "NAVIDROME_PASS", "p")
    monkeypatch.setattr(navidrome, "find_song", lambda title, name: None)


def keep(tid=YT, file=None, write=True, **extra):
    path = Path(file or downloader.DOWNLOAD_DIR / "Kept Song.m4a")
    if write:
        path.write_bytes(DATA)
    entry = {"id": tid, "title": "Kept Song", "channel": "Artist", "duration": 200, "source": sources.parse(tid)[0],
             "file": str(path), **extra}
    history.add(entry)
    return entry


def test_a_kept_song_without_a_library_id_plays_its_saved_file_and_never_its_provider(client, proxied):
    keep()
    whole = client.get(f"/api/stream/{YT}?saved={YT}")
    assert whole.status_code == 200 and whole.data == DATA and whole.mimetype == "audio/mp4"
    assert whole.headers["Cache-Control"] == "no-store" and whole.headers["Accept-Ranges"] == "bytes"
    part = client.get(f"/api/stream/{YT}?saved={YT}&fresh=9-1", headers={"Range": "bytes=100-199"})
    assert part.status_code == 206 and part.data == DATA[100:200]
    assert part.headers["Content-Range"] == f"bytes 100-199/{len(DATA)}"
    tail = client.get(f"/api/stream/{YT}?saved={YT}", headers={"Range": "bytes=-5"})
    assert tail.status_code == 206 and tail.data == DATA[-5:]
    assert client.get(f"/api/stream/{YT}?saved={YT}", headers={"Range": f"bytes={len(DATA)}-"}).status_code == 416
    assert proxied == []


def test_the_saved_file_comes_before_the_library_copy(client, proxied, library):
    keep(nd_id="song-9")
    r = client.get(f"/api/stream/nd:song-9?saved={YT}", headers={"Range": "bytes=0-9"})
    assert r.status_code == 206 and r.data == DATA[:10] and proxied == []


def test_a_missing_saved_file_falls_back_to_the_library_copy_in_the_path(client, proxied, library):
    keep(nd_id="song-9", write=False)  # moved or deleted on the phone since it was kept
    r = client.get(f"/api/stream/nd:song-9?saved={YT}")
    assert r.data == b"proxied:nd:song-9" and proxied == ["nd:song-9"]


def test_a_missing_saved_file_falls_back_to_the_provider_in_the_path(client, proxied):
    keep(write=False)
    assert client.get(f"/api/stream/{YT}?saved={YT}").data == b"proxied:" + YT.encode()
    assert proxied == [YT]


def test_without_the_query_the_path_plays_as_before(client, proxied):
    keep()
    assert client.get(f"/api/stream/{YT}").data == b"proxied:" + YT.encode() and proxied == [YT]


def test_a_song_that_isnt_kept_plays_its_provider(client, proxied):
    assert client.get(f"/api/stream/{YT}?saved={YT}").data == b"proxied:" + YT.encode() and proxied == [YT]


def test_turning_library_playback_off_also_turns_the_saved_file_off(client, proxied):
    keep()
    settings.update({"prefer_library": False})
    assert client.get(f"/api/stream/{YT}?saved={YT}").data == b"proxied:" + YT.encode() and proxied == [YT]


@pytest.mark.parametrize("saved", [OTHER, "nd:song-9", "not a track", "", "../../etc/passwd"])
def test_the_saved_id_must_be_the_song_in_the_path(client, proxied, saved):
    keep()
    keep(OTHER, file=downloader.DOWNLOAD_DIR / "Other.m4a")
    r = client.get(f"/api/stream/{YT}", query_string={"saved": saved})
    assert r.data == b"proxied:" + YT.encode() and proxied == [YT]


def test_only_a_plain_audio_file_reef_saved_is_served(client, proxied, tmp_path):
    outside = tmp_path / "private.m4a"
    outside.write_bytes(b"secret")
    inside = downloader.DOWNLOAD_DIR
    (inside / "link.m4a").symlink_to(outside)
    (inside / "notes.txt").write_text("secret")
    for path in (outside, inside / "link.m4a", inside / ".." / "private.m4a", inside / "notes.txt", "relative.m4a"):
        history._file.save([])
        proxied.clear()
        keep(file=path, write=False)
        r = client.get(f"/api/stream/{YT}?saved={YT}")
        assert b"secret" not in r.data and proxied == [YT], path


def test_a_kept_song_of_a_source_turned_off_still_plays_its_saved_file(client, proxied, monkeypatch):
    monkeypatch.delitem(sources.SOURCES, "sc", raising=False)
    keep("sc:12345")
    assert sources.get("sc") is None
    r = client.get("/api/stream/sc:12345?saved=sc:12345")
    assert r.status_code == 200 and r.data == DATA and proxied == []
    history._file.save([])
    assert client.get("/api/stream/sc:12345?saved=sc:12345").status_code == 404 and proxied == []


def test_a_retired_providers_song_plays_its_saved_file_even_with_library_playback_off(client, proxied, library):
    keep("js:rjkrTnma", nd_id="song-9")
    settings.update({"prefer_library": False})
    r = client.get("/api/stream/nd:song-9?saved=js:rjkrTnma")
    assert r.status_code == 200 and r.data == DATA and proxied == []


def test_lists_do_not_warm_the_provider_for_kept_songs(client, monkeypatch):
    warmed = []
    monkeypatch.setattr(streamer, "prefetch", lambda ids: warmed.extend(ids) or len(ids))
    keep()
    app._prefetch_listed([YT, OTHER])
    with app.app.test_request_context():
        app._page({"tracks": [{"id": YT}, {"id": OTHER}]})
    assert warmed == [OTHER]
    settings.update({"prefer_library": False})  # kept songs stream from their provider then: warm them as before
    warmed.clear()
    app._prefetch_listed([YT, OTHER])
    assert warmed == [YT, OTHER]


# ---------- the client only knows the song's own id (no nd_id yet, or its settings not loaded) ----------

def test_a_missing_file_plays_the_kept_entrys_library_copy_before_the_provider(client, proxied, library):
    keep(nd_id="song-9", write=False)
    assert client.get(f"/api/stream/{YT}?saved={YT}").data == b"proxied:nd:song-9" and proxied == ["nd:song-9"]


def test_a_library_copy_whose_id_was_never_recorded_is_looked_up(client, proxied, library, monkeypatch):
    keep(write=False)
    monkeypatch.setattr(navidrome, "find_song", lambda title, name: {"id": "late-1", "coverArt": "mf-late-1"})
    assert client.get(f"/api/stream/{YT}?saved={YT}").data == b"proxied:nd:late-1"
    assert history.get(YT)["nd_id"] == "late-1"


def test_a_library_copy_that_cannot_stream_falls_back_to_the_provider(client, library, monkeypatch):
    keep(nd_id="song-9", write=False)
    asked = []

    def proxy(track_id, fresh=None):
        asked.append(track_id)
        if track_id.startswith("nd:"):
            raise RuntimeError("Navidrome is down")
        return Response(b"provider", mimetype="audio/mp4")
    monkeypatch.setattr(streamer, "proxy", proxy)
    assert client.get(f"/api/stream/{YT}?saved={YT}").data == b"provider" and asked == ["nd:song-9", YT]


def test_without_library_playback_a_missing_file_goes_to_the_provider(client, proxied, library):
    keep(nd_id="song-9", write=False)
    settings.update({"prefer_library": False})
    assert client.get(f"/api/stream/{YT}?saved={YT}").data == b"proxied:" + YT.encode() and proxied == [YT]


# ---------- the saved file didn't play (a file the phone can't decode): the retry skips it ----------

def test_a_retry_without_the_file_plays_the_library_copy_not_the_same_bytes(client, proxied, library):
    keep(nd_id="song-9")
    r = client.get(f"/api/stream/{YT}?saved={YT}&file=0&fresh=2-1")
    assert r.data == b"proxied:nd:song-9" and DATA not in r.data and proxied == ["nd:song-9"]


def test_a_retry_without_the_file_or_a_library_copy_plays_the_provider(client, proxied):
    keep()
    assert client.get(f"/api/stream/{YT}?saved={YT}&file=0").data == b"proxied:" + YT.encode() and proxied == [YT]


def test_a_retired_songs_retry_without_the_file_never_serves_it_again(client, proxied, library):
    keep("js:rjkrTnma", nd_id="song-9")
    r = client.get("/api/stream/js:rjkrTnma?saved=js:rjkrTnma&file=0")
    assert r.data == b"proxied:nd:song-9" and proxied == ["nd:song-9"]
    history._file.save([])
    keep("js:rjkrTnma")
    r = client.get("/api/stream/js:rjkrTnma?saved=js:rjkrTnma&file=0")
    assert r.status_code == 404 and r.get_json()["block"] == "GONE"


def test_an_android_opus_file_is_served_as_ogg_with_ranges(client, proxied):
    keep(file=downloader.DOWNLOAD_DIR / "Kept Song.opus")
    r = client.get(f"/api/stream/{YT}?saved={YT}", headers={"Range": "bytes=0-99"})
    assert r.status_code == 206 and r.mimetype == "audio/ogg" and r.data == DATA[:100]
    assert r.headers["Content-Range"] == f"bytes 0-99/{len(DATA)}" and r.headers["Cache-Control"] == "no-store"
    assert proxied == []


def test_a_library_copy_answering_an_error_is_closed_and_the_provider_plays(client, library, monkeypatch):
    keep(nd_id="song-9", write=False)
    asked, closed = [], []

    def proxy(track_id, fresh=None):
        asked.append(track_id)
        if track_id.startswith("nd:"):
            with app.app.app_context():
                resp = streamer._fail(502, "UNKNOWN", "upstream answered 503 (dead)")  # what proxy answers, no raise
            resp.call_on_close(lambda: closed.append(track_id))
            return resp
        return Response(DATA[0:2], status=206, mimetype="audio/mp4",
                        headers={"Content-Range": f"bytes 0-1/{len(DATA)}", "Accept-Ranges": "bytes"})
    monkeypatch.setattr(streamer, "proxy", proxy)
    r = client.get(f"/api/stream/{YT}?saved={YT}", headers={"Range": "bytes=0-1"})  # AVPlayer's first probe
    assert r.status_code == 206 and r.data == DATA[0:2] and r.headers["Content-Range"] == f"bytes 0-1/{len(DATA)}"
    assert asked == ["nd:song-9", YT] and closed == ["nd:song-9"]


def test_a_library_copy_error_mid_song_is_not_answered_by_another_source(client, library, monkeypatch):
    keep(nd_id="song-9", write=False)
    asked = []

    def proxy(track_id, fresh=None):
        asked.append(track_id)
        with app.app.app_context():
            return streamer._fail(502, "UNKNOWN", "upstream answered 416 (range)")
    monkeypatch.setattr(streamer, "proxy", proxy)
    for rng in ("bytes=4000-", f"bytes={len(DATA) * 9}-"):
        asked.clear()
        r = client.get(f"/api/stream/{YT}?saved={YT}", headers={"Range": rng})
        assert r.status_code == 502 and asked == ["nd:song-9"], rng


def test_a_range_past_the_saved_files_end_is_416_and_no_other_source_is_asked(client, proxied, library):
    keep(nd_id="song-9")
    r = client.get(f"/api/stream/{YT}?saved={YT}", headers={"Range": f"bytes={len(DATA) + 10}-"})
    assert r.status_code == 416 and proxied == []


def test_a_kept_song_without_any_saved_copy_is_still_warmed(client, monkeypatch):
    warmed = []
    monkeypatch.setattr(streamer, "prefetch", lambda ids: warmed.extend(ids) or len(ids))
    keep(write=False)  # its file is gone and the library has no copy: it streams its provider
    app._prefetch_listed([YT])
    assert warmed == [YT]


def test_a_library_copy_raising_mid_song_is_not_answered_by_another_source(client, library, monkeypatch):
    keep(nd_id="song-9", write=False)
    asked = []

    def proxy(track_id, fresh=None):
        asked.append(track_id)
        raise RuntimeError("Navidrome is down")
    monkeypatch.setattr(streamer, "proxy", proxy)
    r = client.get(f"/api/stream/{YT}?saved={YT}", headers={"Range": "bytes=4000-"})
    assert r.status_code == 502 and r.headers["Cache-Control"] == "no-store" and asked == ["nd:song-9"]
