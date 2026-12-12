"""YouTube, SoundCloud, Spotify and Apple Music are Reef's only providers, whatever an old reef.env, settings.json or
client asks for; the Navidrome library stays as storage for saved songs; and a song saved from a provider Reef retired
keeps its place in the library and plays from its saved copy, never from the provider."""
import json
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest
import requests

import app
import config
import downloader
import history
import importer
import likes
import lyrics
import matching
import navidrome
import playlists
import settings
import sources
import store
import streamer
from sources import navidrome_src

ROOT = Path(__file__).resolve().parent.parent
PROVIDERS = ["yt", "sc", "sp", "ap"]
RETIRED = ["mc", "js", "bg", "ml", "gn", "am", "dz", "qb", "td"]
OLD_FLAGS = ("REEF_JIOSAAVN", "REEF_BUGS_MUSIC", "REEF_MELON_MUSIC", "REEF_GENIE_MUSIC", "REEF_AMAZON_MUSIC",
             "REEF_DEEZER", "REEF_QOBUZ_WEB", "REEF_TIDAL_WEB", "REEF_KEEP_LOSSLESS")
OLD_SETTINGS = ("jiosaavn", "bugs_music", "melon_music", "genie_music", "amazon_music", "deezer", "qobuz_web",
                "tidal_web", "keep_lossless")
JS = "js:rjkrTnma"
DATA = bytes(range(256)) * 20


# ---------- a server whose old configuration turns everything on ----------

PROBE = """
import json, sys
import app, health, settings, sources
c = app.app.test_client()
def status(method, path, **kw):
    return c.open(path, method=method, **kw).status_code
retired = %(retired)r
print(json.dumps({
    "modules": sorted(m for m in sys.modules if m.startswith("sources.") or m == "connection_api"),
    "sources": [(s["key"], s["default"]) for s in c.get("/api/sources").get_json()],
    "health": c.get("/api/health").get_json()["sources"],
    "plan": [n for n, _, _ in health.plan()],
    "default": settings.get("default_source"),
    "schema": sorted(settings.SCHEMA),
    "library": c.get("/api/settings").get_json()["library"],
    "search": {k: status("GET", f"/api/search?q=x&src={k}") for k in [*retired, "nd"]},
    "empty": {k: status("GET", f"/api/search?src={k}") for k in [*retired, "nd", "sc", "sp", "ap", "yt"]},
    "lyrics": {k: status("GET", f"/api/search/lyrics?q=one+two+three&source={k}") for k in [*retired, "nd"]},
    "stream": {k: status("GET", f"/api/stream/{k}:123456") for k in retired},
    "keep": {k: status("POST", "/api/download", json={"id": f"{k}:123456"}) for k in retired},
    "prefetch": c.post("/api/prefetch", json={"ids": [f"{k}:123456" for k in retired]}).get_json()["queued"],
    "patch": {k: status("PATCH", "/api/settings", json={k: True}) for k in %(flags)r},
    "connections": [status("GET", "/api/connections"), *[status(m, f"/api/connections/{k}{p}") for k in ("am", "dz", "qb", "td")
                    for m, p in (("POST", "/connect"), ("POST", "/complete"), ("DELETE", "/pending"), ("DELETE", ""))]],
}))
"""


def probe(tmp_path, default="mc", stored="nd"):
    (tmp_path / "settings.json").write_text(json.dumps({**{k: True for k in OLD_SETTINGS}, "default_source": stored,
                                                        "tracks_api": ["https://tracks.example"]}))
    env = {**os.environ, **{k: "1" for k in OLD_FLAGS}, "REEF_SOUNDCLOUD": "1", "REEF_SPOTIFY_WEB": "1",
           "REEF_APPLE_MUSIC": "1", "REEF_TRACKS_API": "https://tracks.example", "REEF_DEFAULT_SOURCE": default,
           "REEF_HISTORY_FILE": str(tmp_path / "history.json"), "REEF_SETTINGS_FILE": str(tmp_path / "settings.json"),
           "REEF_LOG_DIR": str(tmp_path / "logs"), "REEF_YTMUSIC": "0",
           "REEF_NAVIDROME_URL": "http://127.0.0.1:9", "REEF_NAVIDROME_USER": "u", "REEF_NAVIDROME_PASS": "p"}
    out = subprocess.run([sys.executable, "-c", PROBE % {"retired": RETIRED, "flags": OLD_SETTINGS}], cwd=ROOT, env=env,
                         capture_output=True, text=True, timeout=60)
    assert out.returncode == 0, out.stderr
    return json.loads(out.stdout.splitlines()[-1])


def test_every_old_flag_on_still_gives_exactly_the_four_providers(tmp_path):
    got = probe(tmp_path)
    assert got["sources"] == [[k, k == "yt"] for k in PROVIDERS] and got["health"] == PROVIDERS
    assert got["default"] == "yt"  # neither the stored "nd" nor reef.env's "mc" is a provider
    assert got["modules"] == [f"sources.{m}" for m in (
        "apple_catalog", "base", "catalog_matching", "failover", "invidious", "navidrome_src", "piped", "soundcloud",
        "spotify_catalog", "youtube")]  # nothing retired is even imported
    assert not {*OLD_SETTINGS, "tracks_api"} & set(got["schema"])
    assert not any(name in row for row in got["plan"] for name in store.RETIRED.values())
    assert "Spotify catalog" in got["plan"] and "Apple Music catalog" in got["plan"] and "Navidrome" in got["plan"]
    assert got["library"] == {"enabled": True}


def test_explicit_calls_to_a_retired_provider_are_refused(tmp_path):
    got = probe(tmp_path)
    for name in ("search", "lyrics", "keep", "patch"):
        assert set(got[name].values()) == {400}, (name, got[name])
    assert got["empty"] == {**{k: 400 for k in [*RETIRED, "nd"]}, **{k: 200 for k in PROVIDERS}}
    assert set(got["stream"].values()) == {404} and got["prefetch"] == 0
    assert set(got["connections"]) == {404}
    stored = json.loads((tmp_path / "settings.json").read_text())
    assert all(stored[k] is True for k in OLD_SETTINGS) and stored["tracks_api"]  # the owner's file is left as it was


def test_a_default_that_is_still_a_provider_is_kept(tmp_path):
    assert probe(tmp_path, default="ap", stored="sp")["default"] == "sp"
    assert probe(tmp_path, default="ap", stored="mc")["default"] == "ap"


# ---------- the library as storage ----------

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
def nd(monkeypatch):
    """Navidrome configured, serving DATA as any song and a cover; `asked` is what the stream proxy opened."""
    asked = []
    monkeypatch.setattr(navidrome, "NAVIDROME_USER", "u")
    monkeypatch.setattr(navidrome, "NAVIDROME_PASS", "p")
    monkeypatch.setattr(navidrome, "cover_art", lambda cover, size=300: (b"cover:" + cover.encode(), "image/jpeg"))
    monkeypatch.setattr(navidrome, "find_song", lambda title, name: None)

    class Up:
        def __init__(self, a, b):
            self.status_code, self.body = 206, DATA[a:b + 1]
            self.headers = {"Content-Type": "audio/flac", "Content-Length": str(len(self.body)),
                            "Content-Range": f"bytes {a}-{a + len(self.body) - 1}/{len(DATA)}"}

        def iter_content(self, _n):
            yield self.body

        def close(self):
            pass

    def open_(entry, rng=None):
        asked.append(entry["url"])
        a, _, b = (rng or "bytes=0-").split("=")[1].partition("-")
        return Up(int(a), min(int(b) if b else len(DATA) - 1, len(DATA) - 1)), 0
    monkeypatch.setattr(streamer, "_open", open_)
    yield asked
    streamer._clear_cache()


def keep(tid=JS, file=None, **extra):
    entry = {"id": tid, "title": "Old Song", "channel": "Old Artist", "duration": 200, "source": tid[:2],
             "file": str(file or downloader.DOWNLOAD_DIR / "Old Song.flac"), "art": "https://c.saavncdn.com/1.jpg",
             **extra}
    history.add(entry)
    return entry


def test_the_library_is_storage_not_a_source(client, nd):
    assert sources.get("nd") is navidrome_src.SOURCE and sources.provider("nd") is None
    assert "nd" not in [s["key"] for s in client.get("/api/sources").get_json()]
    r = client.get("/api/stream/nd:song-1", headers={"Range": "bytes=10-19"})
    assert r.status_code == 206 and r.data == DATA[10:20] and "/rest/stream?" in nd[0]
    assert client.get("/api/art/nd:song-1").data == b"cover:mf-song-1"
    assert client.post("/api/download", json={"id": "nd:song-1"}).get_json()["error"].endswith("already in your library")
    assert client.get("/api/settings").get_json()["library"] == {"enabled": True}


def test_without_navidrome_the_library_is_off(client):
    assert sources.get("nd") is None and client.get("/api/stream/nd:song-1").status_code == 404
    assert client.get("/api/settings").get_json()["library"] == {"enabled": False}
    assert client.patch("/api/settings", json={"prefer_library": False}).get_json()["library"] == {"enabled": False}


# ---------- songs saved from a retired provider ----------

@pytest.mark.parametrize("key", ["mc", "js"])  # the retired providers whose songs could be kept
def test_a_saved_song_plays_from_its_own_file(client, key):
    entry = keep(f"{key}:111")
    Path(entry["file"]).write_bytes(DATA)
    whole = client.get(f"/api/stream/{key}:111")
    assert whole.status_code == 200 and whole.data == DATA and whole.mimetype == "audio/flac"
    assert whole.headers["Accept-Ranges"] == "bytes" and whole.headers["Content-Length"] == str(len(DATA))
    part = client.get(f"/api/stream/{key}:111?fresh=7-1", headers={"Range": "bytes=100-199"})
    assert part.status_code == 206 and part.data == DATA[100:200]
    assert part.headers["Content-Range"] == f"bytes 100-199/{len(DATA)}"
    tail = client.get(f"/api/stream/{key}:111", headers={"Range": "bytes=-5"})
    assert tail.status_code == 206 and tail.data == DATA[-5:]
    assert client.get(f"/api/stream/{key}:111", headers={"Range": f"bytes={len(DATA)}-"}).status_code == 416


def test_a_saved_song_without_its_file_plays_its_library_copy(client, nd):
    keep(nd_id="song-9")  # the file was moved inside the music folder: Navidrome still has it
    r = client.get(f"/api/stream/{JS}", headers={"Range": "bytes=0-9"})
    assert r.status_code == 206 and r.data == DATA[:10] and "id=song-9" in nd[0]


def test_the_library_copy_is_found_when_its_id_was_never_recorded(client, nd, monkeypatch):
    keep()
    monkeypatch.setattr(navidrome, "find_song", lambda title, name: {"id": "late-1", "coverArt": "mf-late-1"}
                        if (title, name) == ("Old Song", "Old Song.flac") else None)
    assert client.get(f"/api/stream/{JS}", headers={"Range": "bytes=0-9"}).status_code == 206 and "id=late-1" in nd[0]
    assert history.get(JS)["nd_id"] == "late-1"
    assert client.get(f"/api/art/{JS}").data == b"cover:mf-late-1"


def test_a_saved_songs_cover_is_the_librarys_never_the_providers(client, nd, monkeypatch):
    keep(nd_id="song-9", nd_cover="al-9")
    assert client.get(f"/api/art/{JS}").data == b"cover:al-9"
    monkeypatch.setattr(navidrome, "cover_art", lambda *a, **k: (_ for _ in ()).throw(RuntimeError("down")))
    r = client.get(f"/api/art/{JS}")
    assert r.status_code == 404 and "Location" not in r.headers
    assert client.get("/api/art/js:unsaved").status_code == 404


def test_only_a_plain_audio_file_reef_saved_is_ever_served(client, tmp_path):
    outside = tmp_path / "private.flac"
    outside.write_bytes(b"secret")
    inside = downloader.DOWNLOAD_DIR
    (inside / "link.flac").symlink_to(outside)
    (inside / "linked").symlink_to(tmp_path)
    (inside / "notes.txt").write_text("secret")
    (inside / "folder.flac").mkdir()
    for path in (outside, inside / "link.flac", inside / "linked" / "private.flac", inside / ".." / "private.flac",
                 inside / "notes.txt", inside / "folder.flac", inside / "gone.flac", "relative.flac"):
        keep(file=path)
        r = client.get(f"/api/stream/{JS}")
        assert r.status_code == 404 and b"secret" not in r.data, path


def test_a_song_that_was_never_saved_is_gone(client, nd):
    for key in RETIRED:
        r = client.get(f"/api/stream/{key}:123")
        assert r.status_code == 404 and r.get_json()["block"] == "GONE"
        assert store.RETIRED[key] in r.get_json()["error"]
    assert nd == []


def test_old_songs_stay_in_the_library(client, nd, monkeypatch):
    """Likes, playlists, kept entries, lyrics and deletion all still take a retired provider's id."""
    entry = keep(nd_id="song-9")
    Path(entry["file"]).write_bytes(DATA)
    track = {"id": JS, "title": "Old Song", "channel": "Old Artist", "duration": 200}
    assert client.put(f"/api/likes/{JS}", json=track).status_code == 201
    pid = client.post("/api/playlists", json={"name": "Mix", "tracks": [track, {**track, "id": "td:1"}]}).get_json()["id"]
    rows = client.get(f"/api/playlists/{pid}").get_json()["tracks"]
    assert [(t["id"], t["source"], t["kept"], t.get("nd_id")) for t in rows] == \
        [(JS, "js", True, "song-9"), ("td:1", "td", False, None)]
    assert client.get("/api/likes").get_json()[0]["nd_id"] == "song-9"
    info = client.get(f"/api/stream/{JS}/info").get_json()
    assert info["source"] == "js" and info["kept"]["file"].endswith("Old Song.flac")
    monkeypatch.setattr(lyrics, "for_display", lambda tid, title, artist, *a: {"synced": None, "plain": f"{tid} {title}",
                                                                              "instrumental": False})
    assert client.get(f"/api/lyrics/{JS}").get_json()["plain"] == f"{JS} Old Song"
    assert client.put(f"/api/lyrics/{JS}/offset", json={"ms": 500}).get_json() == {"offset_ms": 500}
    monkeypatch.setattr(navidrome, "rescan", lambda: True)
    assert client.delete(f"/api/history/{JS}").get_json()["deleted"] is True
    assert not Path(entry["file"]).exists() and likes.ids() == {JS}
    assert playlists.get(pid)["tracks"][0]["id"] == JS


def test_an_old_lossless_upgrade_still_counts_as_the_youtube_song(client):
    entry = keep("mc:99", upgraded_from="kJQP7kiw5Fk", nd_id="song-9")
    Path(entry["file"]).write_bytes(DATA)
    marked = app._mark_kept([{"id": "kJQP7kiw5Fk"}])[0]
    assert marked["kept"] is True and marked["nd_id"] == "song-9"
    r = client.post("/api/download", json={"id": "kJQP7kiw5Fk", "title": "Despacito"})
    assert r.status_code == 409 and r.get_json()["entry"]["id"] == "mc:99"


# ---------- old matches ----------

def test_an_old_match_to_an_unsaved_retired_song_is_matched_again(client, monkeypatch):
    yt = {"id": "bbbbbbbbbbb", "title": "Old Song", "channel": "Old Artist", "duration": 200, "source": "yt"}
    monkeypatch.setattr(app.ytmusic, "enabled", lambda: True)
    monkeypatch.setattr(app.ytmusic, "search", lambda q, limit: [dict(yt)])
    old = {"id": JS, "title": "Old Song", "channel": "Old Artist"}
    body = {"title": "Old Song", "artist": "Old Artist", "key": "imp:1"}
    for manual in (False, True):
        matching.remember("imp:1", old, 0.9, manual=manual)
        assert client.post("/api/match", json=body).get_json()["track"]["id"] == "bbbbbbbbbbb"
        assert client.post("/api/match/candidates", json=body).get_json()["pinned"] is None
    assert matching.cached("imp:1")["id"] == JS  # the owner's fix is still on file
    keep()  # once saved, it plays
    assert client.post("/api/match", json=body).get_json()["track"]["id"] == JS
    assert client.put("/api/match/imp:2", json={"id": JS}).status_code == 200


def test_an_import_never_turns_into_an_unplayable_song(client):
    p = importer.create(importer.parse("Track Name,Artist Name(s)\nOld Song,Old Artist\n", "x.csv"))
    key = p["tracks"][0]["key"]
    matching.remember(key, {"id": JS, "title": "Old Song", "channel": "Old Artist"}, 0.9)
    assert importer.materialize(p["id"]) == 0
    matching.remember(key, {"id": "bbbbbbbbbbb", "title": "Old Song", "channel": "Old Artist"}, 0.9, now=time.time())
    assert importer.materialize(p["id"]) == 1


def test_settings_keep_unknown_keys_when_saving(client):
    config.SETTINGS_FILE.write_text(json.dumps({"deezer": True, "tracks_api": ["https://t.example"], "default_source": "dz"}))
    assert settings.get("default_source") == "yt" and sources.default_key() == "yt"
    assert client.patch("/api/settings", json={"replaygain": False}).status_code == 200
    assert json.loads(config.SETTINGS_FILE.read_text()) == {"deezer": True, "tracks_api": ["https://t.example"],
                                                            "default_source": "dz", "replaygain": False}
