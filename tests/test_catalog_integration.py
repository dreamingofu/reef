"""The five catalog sources (Spotify, Apple Music, Bugs, Melon, Genie) wired into Reef: registration, the real
streamer (resolve / proxy / cache / hooks) playing them through a match, and the API around their ids.

Offline: the audio sources are fakes registered as "yt" / "mc" (each records the hooks it is handed); the catalog is
the real SpotifyCatalog with its metadata lookup stubbed, so every catalog_matching / streamer path is the real one.
"""
import threading

import pytest
import requests

import app
import config
import errors
import health
import matching
import settings
import sources
import streamer
from sources import catalog_matching as cm
from sources.base import Source
from sources.spotify_catalog import SpotifyCatalog
from sources.youtube import client_of

NATIVE = "4PTG3Z6ehGkBFwjybzWkR8"
ORIGIN = f"sp:{NATIVE}"
A, B = "abcdefghijk", "lmnopqrstuv"
CATALOGS = {"sp": "spotify_web", "ap": "apple_music", "bg": "bugs_music", "ml": "melon_music", "gn": "genie_music"}
SONG = {"title": "Fixture Song", "artist": "Fixture Artist", "album": "Fixture Album", "duration": 200}


class Audio(Source):
    """A YouTube- or Monochrome-like audio source. `formats=False` gives URLs without format ids (Monochrome)."""
    can_keep = True

    def __init__(self, key, name, formats=True):
        self.key, self.name, self.formats = key, name, formats
        self.on = True
        self.calls = []
        self.results = []           # what search returns
        self.search_gate = None     # an Event a search waits on

    def enabled(self):
        return self.on

    def search(self, q, limit):
        found = [dict(r) for r in self.results]  # what the service had when the search went out
        self.calls.append(("search", q))
        if self.search_gate is not None:
            self.search_gate.wait(5)
        return found

    def resolve(self, native, turn=None):
        self.calls.append(("resolve", native))
        if self.formats:
            n = sum(1 for c in self.calls if c[0] == "resolve")
            url = f"https://rr1.googlevideo.com/videoplayback?id={native}&c=WEB&itag=140&lmt=1{n}&clen=6000&dur=200.0"
        else:
            url = f"https://audio.example/{native}.flac"
        return {"url": url, "headers": {}, "mime": "audio/mp4", "ext": "m4a", "duration": 200}

    def usable(self, native, entry):
        self.calls.append(("usable", native, entry.get("client")))
        return True

    def failed(self, native, entry, verdict):
        self.calls.append(("failed", native, verdict))

    def forget(self, native):
        self.calls.append(("forget", native))

    def did(self, kind):
        return [c[1] for c in self.calls if c[0] == kind]


def song(vid, key="yt"):
    tid = vid if key == "yt" else f"{key}:{vid}"
    return {"id": tid, "title": SONG["title"], "channel": SONG["artist"], "duration": SONG["duration"], "source": key}


@pytest.fixture
def env(monkeypatch, tmp_path):
    for name in ("SETTINGS_FILE", "MATCHES_FILE", "LIKES_FILE", "PLAYLISTS_FILE", "LISTENS_FILE"):
        monkeypatch.setattr(config, name, tmp_path / f"{name.lower()}.json")
    monkeypatch.setattr(config, "FAKE_WALL", False)
    monkeypatch.setattr(streamer, "_sleep", lambda s: None)
    settings.update({"spotify_web": True})
    yt, mc = Audio("yt", "YouTube"), Audio("mc", "Monochrome", formats=False)
    yt.results = [song(A)]
    cat = SpotifyCatalog()
    cat.info = lambda native, hint=None: dict(SONG)
    monkeypatch.setattr(sources, "SOURCES", {"yt": yt, "mc": mc, "sp": cat})
    monkeypatch.setattr(app, "_link_track", lambda vid: song(vid))  # the manual fix's lookup: no YouTube Music

    def wipe():
        with streamer._lock:
            for d in (streamer._cache, streamer._gen, streamer._served, streamer._fresh_tokens, streamer._inflight):
                d.clear()
        cm.clear()
    wipe()
    yield type("Env", (), {"yt": yt, "mc": mc, "cat": cat})
    wipe()


def pin(vid):
    r = app.app.test_client().put(f"/api/match/{ORIGIN}", json={"id": vid, "title": SONG["title"],
                                                               "artist": SONG["artist"]})
    assert r.status_code == 200, r.get_json()


# ---------- registration ----------

def test_the_five_catalogs_register_off_by_default(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "SETTINGS_FILE", tmp_path / "settings.json")
    by_key = {s.key: s for s in sources.ALL}
    for key, flag in CATALOGS.items():
        assert settings.SCHEMA[flag]["type"] == "bool" and settings.get(flag) is False
        src = by_key[key]
        assert src.catalog_only is True and src.can_keep is False and not src.enabled()
        assert key not in sources.SOURCES  # registered at start only when on
        assert src.describe() == {"key": key, "name": src.name, "can_keep": False, "codec_label": "",
                                  "catalog_only": True, "playback": "matched"}
        client = app.app.test_client()
        assert client.get(f"/api/stream/{key}:abc").status_code == 404
        assert client.get(f"/api/search?q=x&src={key}").status_code == 400
    # Only implemented sources are choices; a choice that isn't on falls back to YouTube.
    assert set(settings.SCHEMA["default_source"]["choices"]) == {s.key for s in sources.ALL}
    settings.update({"default_source": "sp"})
    assert sources.default_key() == "yt"


def test_an_enabled_catalog_lists_as_matched_audio(env):
    body = app.app.test_client().get("/api/sources").get_json()
    sp = next(r for r in body if r["key"] == "sp")
    assert sp == {"key": "sp", "name": "Spotify", "can_keep": False, "codec_label": "", "catalog_only": True,
                  "playback": "matched", "default": False}
    assert all("catalog_only" not in r for r in body if r["key"] != "sp")  # audio sources keep their shape


# ---------- the streamer playing a catalog song ----------

def test_resolve_keeps_the_validated_match_and_reuses_the_cache(env):
    e1 = streamer.resolve(ORIGIN)
    assert e1["matched"]["id"] == A and e1["matched"]["source"] == "yt" and e1["matched"]["origin"] == ORIGIN
    assert isinstance(e1["matched"]["score"], float) and 0 < e1["matched"]["score"] <= 1
    assert set(e1["matched"]) == {"id", "source", "origin", "score"}
    assert e1["client"] == client_of(e1["url"]) == "web"  # the YouTube client still comes from the URL
    assert streamer.resolve(ORIGIN) is e1  # a cache hit: no second search or resolve
    assert env.yt.did("resolve") == [A] and len(env.yt.did("search")) == 1
    assert ("usable", A, "web") in env.yt.calls  # the hit asked the source the stream really came from


def test_a_manual_fix_with_an_empty_cache_plays_without_searching(env):
    pin(B)
    e = streamer.resolve(ORIGIN)
    assert e["matched"]["id"] == B and e["matched"]["score"] is None
    assert env.yt.did("search") == [] and env.yt.did("resolve") == [B]
    assert streamer.resolve(ORIGIN) is e and env.yt.did("usable") == [B]


def test_a_manual_fix_after_playing_the_automatic_match_wins(env):
    e1 = streamer.resolve(ORIGIN)
    assert e1["matched"]["id"] == A
    pin(B)  # PUT /api/match/<catalog id> doesn't touch the streamer's cache: the hook must refuse e1
    e2 = streamer.resolve(ORIGIN)
    assert e2 is not e1 and e2["matched"]["id"] == B and B in e2["url"]
    assert env.yt.did("resolve") == [A, B]


def test_a_late_failure_of_the_old_match_goes_to_it_and_never_poisons_the_new_one(env):
    e1 = streamer.resolve(ORIGIN)
    pin(B)
    e2 = streamer.resolve(ORIGIN)
    streamer._refresh(ORIGIN, e1, "denied")  # e1's 403 arrives after e2 replaced it
    assert ("failed", A, "denied") in env.yt.calls and not [c for c in env.yt.calls if c[:2] == ("failed", B)]
    assert streamer.resolve(ORIGIN) is e2  # B's entry stays cached and playing
    assert env.yt.did("resolve") == [A, B]


def test_turning_the_catalog_off_rejects_its_cached_stream(env):
    streamer.resolve(ORIGIN)
    settings.update({"spotify_web": False})
    with pytest.raises(cm.SourceUnavailable):
        streamer.resolve(ORIGIN)
    assert env.yt.did("resolve") == [A]  # nothing more was resolved for it
    r = app.app.test_client().get(f"/api/stream/{ORIGIN}")
    assert r.status_code == 502 and "off" in r.get_json()["error"]


def test_turning_the_audio_source_off_rejects_the_cached_match(env):
    streamer.resolve(ORIGIN)
    env.yt.on = False
    env.mc.on = False
    with pytest.raises(cm.SourceUnavailable):
        streamer.resolve(ORIGIN)
    assert env.yt.did("resolve") == [A]


class Catalog(Source):
    """A catalog source whose resolve answers whatever entry a test gives it."""
    key, name, catalog_only = "sp", "Spotify", True

    def __init__(self, entry):
        self.entry = entry

    def resolve(self, native, turn=None):
        return dict(self.entry)


URL = "https://rr1.googlevideo.com/videoplayback?c=WEB&itag=140&lmt=1&clen=6000"
GOOD = {"id": A, "source": "yt", "origin": ORIGIN, "score": 0.9}


@pytest.mark.parametrize("matched", [
    None, "abcdefghijk", [A],
    {**GOOD, "origin": "sp:3n3Ppam7vgaVa1iaRUc9Lp"},   # another catalog song
    {**GOOD, "origin": None}, {k: v for k, v in GOOD.items() if k != "origin"},
    {**GOOD, "id": f"yt:{A}"},                        # not canonical (YouTube ids are bare)
    {**GOOD, "id": "short"}, {**GOOD, "id": None},
    {**GOOD, "source": "mc"},                         # not the id's own source
    {**GOOD, "id": "mc:123", "source": "yt"},
    {**GOOD, "id": "sp:3n3Ppam7vgaVa1iaRUc9Lp", "source": "sp"},  # a catalog never plays a catalog
    {**GOOD, "id": "nd:abc", "source": "nd"}, {**GOOD, "id": "js:abc", "source": "js"},
    {**GOOD, "score": True}, {**GOOD, "score": float("nan")}, {**GOOD, "score": float("inf")},
    {**GOOD, "score": 1.5}, {**GOOD, "score": -0.1}, {**GOOD, "score": "0.9"}, {**GOOD, "score": 10 ** 400},
])
def test_a_catalog_entry_without_a_valid_match_fails_closed(env, monkeypatch, matched):
    entry = {"url": URL, "mime": "audio/mp4", "ext": "m4a"}
    if matched is not None:
        entry["matched"] = matched
    monkeypatch.setitem(sources.SOURCES, "sp", Catalog(entry))
    with pytest.raises(ValueError):
        streamer.resolve(ORIGIN)
    assert ORIGIN not in streamer._cache


def test_a_match_whose_audio_source_is_off_fails_closed(env, monkeypatch):
    monkeypatch.setitem(sources.SOURCES, "sp", Catalog({"url": URL, "matched": GOOD}))
    env.yt.on = False
    with pytest.raises(ValueError):
        streamer.resolve(ORIGIN)
    monkeypatch.delitem(sources.SOURCES, "yt")
    with pytest.raises(ValueError):
        streamer.resolve(ORIGIN)


def test_only_the_match_fields_are_kept_and_other_sources_carry_none(env, monkeypatch):
    monkeypatch.setitem(sources.SOURCES, "sp", Catalog({"url": URL, "matched": {**GOOD, "score": 1, "url": "x",
                                                                               "headers": {"a": "b"}}}))
    e = streamer.resolve(ORIGIN)
    assert e["matched"] == {"id": A, "source": "yt", "origin": ORIGIN, "score": 1.0}
    env.yt.resolve = lambda native, turn=None: {"url": URL, "matched": GOOD}  # an audio source can't claim one
    assert "matched" not in streamer.resolve(B)


def test_forget_while_a_search_is_running_publishes_no_stale_match(env):
    env.yt.search_gate = threading.Event()
    out = {}
    t = threading.Thread(target=lambda: out.update(r=streamer._resolve(ORIGIN, foreground=False)))
    t.start()
    for _ in range(200):
        if env.yt.did("search"):
            break
        threading.Event().wait(0.01)
    # What ?fresh= does while the prefetch is still searching: drop the stream, forget the match.
    streamer._invalidate(ORIGIN)
    env.cat.forget(NATIVE)
    env.yt.results = [song(B)]
    env.yt.search_gate.set()
    t.join(5)
    assert out["r"][0]["matched"]["id"] == A  # the prefetch got its answer...
    assert ORIGIN not in streamer._cache      # ...but published nothing: neither the stream
    assert cm.matched(env.cat, NATIVE) is None  # nor the match
    env.yt.search_gate = None
    assert streamer.resolve(ORIGIN)["matched"]["id"] == B  # the next play matches afresh


# ---------- the proxy: same recording mid-song ----------

class Up:
    def __init__(self, status, body=b"", start=0, total=6000):
        self.status_code, self.body = status, body
        end = start + len(body) - 1
        self.headers = {"Content-Type": "audio/mp4", "Content-Length": str(len(body))}
        if status == 206:
            self.headers["Content-Range"] = f"bytes {start}-{end}/{total}"

    def iter_content(self, _size):
        yield self.body

    def close(self):
        pass


DATA = bytes(range(256)) * 24  # 6144 bytes


def serve(monkeypatch, deny=()):
    """A Range-aware upstream for every URL; URLs containing any of `deny` answer 403. Returns the opened URLs."""
    opened = []

    def open_(entry, rng=None):
        opened.append(entry["url"])
        if any(d in entry["url"] for d in deny):
            return Up(403), 0
        a, _, b = (rng or "bytes=0-").split("=")[1].partition("-")
        a, b = int(a), min(int(b) if b else len(DATA) - 1, len(DATA) - 1)
        return Up(206, DATA[a:b + 1], a, len(DATA)), 0
    monkeypatch.setattr(streamer, "_open", open_)
    return opened


def get(rng, path=f"/api/stream/{ORIGIN}"):
    return app.app.test_client().get(path, headers={"Range": rng})


@pytest.mark.parametrize("formats", [False, True])
def test_a_new_match_mid_song_is_refused_not_spliced(env, monkeypatch, formats):
    audio = env.yt if formats else env.mc
    if not formats:  # a Monochrome match: its URLs have no format ids (_ident None)
        env.yt.on = False
        env.mc.results = [song("111", "mc")]
    serve(monkeypatch)
    first = get("bytes=0-99")
    assert first.status_code == 206 and first.data == DATA[:100]
    pin(B if formats else "mc:222")
    mid = get("bytes=100-199")
    assert mid.status_code == 502 and mid.get_json()["block"] == errors.EXPIRED
    assert audio.did("resolve")[-1] == (B if formats else "222")


def test_a_refreshed_url_of_another_match_mid_song_is_refused(env, monkeypatch):
    env.yt.on = False
    env.mc.results = [song("111", "mc")]
    serve(monkeypatch)
    assert get("bytes=0-99").status_code == 206
    serve(monkeypatch, deny=("111",))  # the match's upload died; the re-match finds another recording
    env.mc.results = [song("222", "mc")]
    cm.clear()
    mid = get("bytes=100-199")
    assert mid.status_code == 502 and mid.get_json()["block"] == errors.EXPIRED
    assert ("failed", "111", "expired") in env.mc.calls


def test_the_same_match_keeps_playing_mid_song(env, monkeypatch):
    env.yt.on = False
    env.mc.results = [song("111", "mc")]
    opened = serve(monkeypatch)
    assert get("bytes=0-99").status_code == 206
    streamer._invalidate(ORIGIN)  # a new URL for the same recording (an expiry)
    mid = get("bytes=100-199")
    assert mid.status_code == 206 and mid.data == DATA[100:200]
    assert env.mc.did("resolve") == ["111", "111"] and len(opened) == 2


def test_same_file_rules_for_the_existing_sources_are_unchanged():
    yt = {"itag": "140", "lmt": "1", "clen": 6000}
    assert streamer._same_file(yt, dict(yt))
    assert not streamer._same_file(yt, {**yt, "lmt": "2"})
    assert streamer._same_file({}, {})  # Monochrome / Navidrome: one file per track
    a, b = {"matched": {"id": "mc:1"}}, {"matched": {"id": "mc:2"}}
    assert not streamer._same_file(a, b) and streamer._same_file(a, {"matched": {"id": "mc:1"}})
    assert not streamer._same_file({**yt, "matched": {"id": A}}, {**yt, "matched": {"id": B}})


def test_an_existing_source_mid_song_is_unchanged(env, monkeypatch):
    serve(monkeypatch)
    path = "/api/stream/mc:111"
    assert get("bytes=0-99", path).status_code == 206
    streamer._invalidate("mc:111")
    assert get("bytes=100-199", path).status_code == 206
    assert env.mc.did("resolve") == ["111", "111"]


def test_the_stream_keeps_the_catalog_id_and_says_what_it_plays(env, monkeypatch):
    serve(monkeypatch)
    r = get("bytes=0-99")
    assert r.status_code == 206
    info = app.app.test_client().get(f"/api/stream/{ORIGIN}/info").get_json()
    assert info["id"] == ORIGIN and info["source"] == "sp" and info["stream"]["client"] == "web"
    assert streamer._served[ORIGIN][1] == A


# ---------- the API around catalog ids ----------

def test_search_returns_catalog_ids_and_errors_as_json(env, monkeypatch):
    hit = {"id": ORIGIN, "title": SONG["title"], "channel": SONG["artist"], "duration": 200}
    monkeypatch.setattr(env.cat, "search", lambda q, limit: [dict(hit)])
    monkeypatch.setattr(streamer, "prefetch", lambda ids: 0)
    body = app.app.test_client().get("/api/search?q=x&src=sp").get_json()
    assert [(r["id"], r["source"], r.get("kept")) for r in body] == [(ORIGIN, "sp", False)]

    def down(q, limit):
        raise cm.SourceUnavailable("Spotify couldn't search")
    monkeypatch.setattr(env.cat, "search", down)
    r = app.app.test_client().get("/api/search?q=x&src=sp")
    assert r.status_code == 502 and "error" in r.get_json()


def test_likes_playlists_and_listens_keep_catalog_ids(env):
    c = app.app.test_client()
    ap = "ap:1440857781"
    track = {"id": ORIGIN, "title": SONG["title"], "channel": SONG["artist"], "duration": 200}
    assert c.put(f"/api/likes/{ORIGIN}", json=track).status_code == 201
    assert [t["id"] for t in c.get("/api/likes").get_json()] == [ORIGIN]
    assert c.put(f"/api/likes/{ORIGIN}", json={**track, "id": "sp:other"}).status_code == 400
    pid = c.post("/api/playlists", json={"name": "Mix", "tracks": [track]}).get_json()["id"]
    added = c.post(f"/api/playlists/{pid}/tracks", json={"tracks": [{**track, "id": ap}, {"id": "sp:bad id"}]})
    assert added.get_json()["added"] == 1 and added.get_json()["skipped"] == 1
    moved = c.post(f"/api/playlists/{pid}/move", json={"from": 1, "to": 0}).get_json()
    assert [t["id"] for t in moved["tracks"]] == [ap, ORIGIN]
    assert c.delete(f"/api/playlists/{pid}/tracks/0?id={ORIGIN}").status_code == 409  # the guard holds
    left = c.delete(f"/api/playlists/{pid}/tracks/0?id={ap}").get_json()
    assert [t["id"] for t in left["tracks"]] == [ORIGIN]
    r = c.post("/api/listens", json={**track, "played_s": 120, "started_at": 1_700_000_000})
    assert r.status_code == 201 and r.get_json()["entry"]["id"] == ORIGIN
    assert c.delete(f"/api/likes/{ORIGIN}").status_code == 204


def test_keeping_a_catalog_song_is_refused_truthfully(env):
    r = app.app.test_client().post("/api/download", json={"id": ORIGIN, "title": "T", "channel": "C"})
    assert r.status_code == 400 and "matched recording" in r.get_json()["error"]


@pytest.mark.parametrize("key, status", [
    (ORIGIN, 200),
    ("sp:bad id", 404),                  # names a track id, but not a canonical one
    (f"yt:{A}", 404),                    # the canonical YouTube id is bare
    ("q:fixture artist|fixture song", 200),  # an import's own key, unchanged
])
def test_a_manual_fix_key_that_names_a_track_must_be_canonical(env, key, status):
    r = app.app.test_client().put(f"/api/match/{key}", json={"id": A})
    assert r.status_code == status
    if status == 200:
        assert matching.cached(key)["id"] == A


def test_health_reports_catalogs_as_metadata_only(env, monkeypatch):
    rows = {n: (k, fn) for n, k, fn in health.plan()}
    assert rows["Spotify catalog"][0] == "catalog" and rows["Spotify catalog"][1] is not None
    for name in ("Apple Music catalog", "Bugs catalog", "Melon catalog", "Genie catalog"):
        assert rows[name] == ("catalog", None)  # off: nothing to check
    monkeypatch.setattr(env.cat, "search", lambda q, limit: [{"id": ORIGIN}])
    status, detail = health.check_catalog(env.cat)
    assert status == "ONLINE" and "metadata only" in detail and "match" in detail
    off = [r for r in health.run([("Bugs catalog", "catalog", None)])]
    assert off[0]["status"] == "DISABLED" and "metadata only" in off[0]["detail"]

    def down(q, limit):
        raise requests.ConnectionError("refused")
    monkeypatch.setattr(env.cat, "search", down)
    assert health.check_catalog(env.cat)[0] == "OFFLINE"


# ---------- /api/thumb: the sources' exact artwork hosts ----------

@pytest.mark.parametrize("url, ok", [
    ("https://i.scdn.co/image/ab67616d00001e02ff9ca10b55ce82ae553c8228", True),
    ("https://is1-ssl.mzstatic.com/image/thumb/Music/v4/aa/bb/600x600bb.jpg", True),
    ("https://is5-ssl.mzstatic.com/image/thumb/x/300x300bb.jpg", True),
    ("https://image.bugsm.co.kr/album/images/500/1/123.jpg", True),
    ("https://cdnimg.melon.co.kr/cm2/album/images/1/2/500.jpg?304808", True),
    ("https://image.genie.co.kr/Y/IMAGE/IMG_ALBUM/1/2/600x600.JPG", True),
    ("https://c.saavncdn.com/123/Song-English-2020-500x500.jpg", True),
    ("https://evil.i.scdn.co/image/x", False),             # no subdomains of an exact host
    ("https://i.scdn.co.evil.example/image/x", False),
    ("https://is9-ssl.mzstatic.com/image/x.jpg", False),
    ("https://mzstatic.com/image/x.jpg", False),
    ("https://aac.saavncdn.com/123/x_320.mp4", False),     # JioSaavn's audio host is not an image host
    ("http://i.scdn.co/image/x", False),
    ("https://i.scdn.co:444/image/x", False),
    ("https://user@i.scdn.co/image/x", False),
    ("https://music.apple.com/x.jpg", False),
])
def test_thumb_accepts_only_the_exact_artwork_hosts(url, ok):
    assert (app.thumb_source(url, 64) is not None) is ok


class ArtSession:
    def __init__(self, status, mime, body=b"img", headers=None):
        self.status, self.mime, self.body, self.headers = status, mime, body, headers or {}
        self.redirects = []

    def get(self, url, timeout=None, stream=False, allow_redirects=True):
        self.redirects.append(allow_redirects)
        sess = self

        class R:
            status_code = sess.status
            headers = {"Content-Type": sess.mime, **sess.headers}

            def iter_content(self, _n):
                yield sess.body

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False
        return R()


@pytest.mark.parametrize("status, mime, body, code", [
    (200, "image/jpeg", b"\xff\xd8jpeg", 200),
    (302, "image/jpeg", b"", 404),            # a redirect is refused, not followed
    (200, "image/svg+xml", b"<svg/>", 404),   # raster only
    (200, "text/html", b"<html>", 404),
    (200, "image/jpeg", b"x" * (app.ART_TINY_BYTES + 1), 404),  # the existing size cap
])
def test_thumb_fetches_catalog_art_under_the_existing_caps(monkeypatch, status, mime, body, code):
    sess = ArtSession(status, mime, body, {"Location": "https://evil.example/x.jpg"} if status == 302 else None)
    monkeypatch.setattr(app, "_art_session", sess)
    with app._tiny_lock:
        app._tiny_art.clear()
    url = f"https://i.scdn.co/image/{status}{mime.replace('/', '')}{len(body)}"
    r = app.app.test_client().get("/api/thumb", query_string={"u": url})
    assert r.status_code == code and sess.redirects == [False]
    with app._tiny_lock:
        app._tiny_art.clear()
