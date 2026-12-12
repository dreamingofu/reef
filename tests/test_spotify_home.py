"""Home's charts, moods and genres from Spotify, played as YouTube audio (spotify_embed.py, spotify_home.py, yt_links.py,
charts.py, tiles.py and their routes): the embed page parser, strict links, the bounded background worker, reads that
never ask the network, blocks, outages and the off switch. Offline: the embed fetch and YouTube Music are fakes."""
import json
import time

import pytest
import requests

import app
import blocklist
import charts
import config
import history
import home
import likes
import listens
import matching
import settings
import spotify_embed
import spotify_home
import streamer
import tiles
import yt_links
import ytmusic

GLOBAL = spotify_home.CHARTS["ZZ"][1]
NOW = 1_800_000_000.0


def sid(n, salt="A"):
    return f"{salt}{n:021d}"


def vid(n):
    return f"y{n:010d}"


def song(n, artist=None, salt="A"):
    return {"id": sid(n, salt), "title": f"Tune Number {n}", "artists": artist or [f"Singer {n}"], "duration": 200,
            "explicit": n == 2}


def page(pid, songs, title="Top 50 - Global", **entity):
    """An embed page as Spotify serves it."""
    doc = {"props": {"pageProps": {"state": {"data": {"entity": {
        "type": "playlist", "id": pid, "uri": f"spotify:playlist:{pid}", "name": title, "title": title,
        "subtitle": "Spotify", "coverArt": {"sources": [{"url": "https://i.scdn.co/image/" + "ab" * 20}]},
        "trackList": [{"uri": f"spotify:track:{s['id']}", "uid": "u", "title": s["title"],
                       "subtitle": ",\xa0".join(s["artists"]), "isExplicit": s["explicit"],
                       "duration": s["duration"] * 1000, "entityType": "track"} for s in songs], **entity}}}}}}
    return f'<html><script id="__NEXT_DATA__" type="application/json">{json.dumps(doc)}</script></html>'.encode()


class World:
    """Spotify (playlist id -> page) and YouTube Music (song number -> result), with every request recorded."""

    def __init__(self):
        self.fetched, self.searched, self.down, self.songs = [], [], None, {}
        self.yt_error = None

    def fetch(self, pid):
        self.fetched.append(pid)
        if self.down:
            raise self.down
        return page(pid, self.songs.get(pid) or [song(n) for n in range(1, 13)],
                    "Top 50 - Global" if pid == GLOBAL else f"List {pid[-4:]}")

    def search(self, q, limit=10):
        self.searched.append(q)
        if self.yt_error:
            raise self.yt_error
        n = next((int(w) for w in q.split() if w.isdigit()), 0)
        return [self.result(n)] if n else []

    def result(self, n, **over):
        return {"id": vid(n), "title": f"Tune Number {n}", "channel": f"Singer {n}",
                "artists": [{"name": f"Singer {n}", "id": "UC" + f"{n:022d}"}], "album": "LP", "album_id": None,
                "duration": 201, "thumb": "https://lh3.googleusercontent.com/x=w544-h544-l90-rj", "explicit": False,
                "source": "yt", **over}


@pytest.fixture
def world(monkeypatch, tmp_path):
    w = World()
    for name in ("SPOTIFY_HOME_FILE", "YT_LINKS_FILE", "SETTINGS_FILE", "BLOCKLIST_FILE", "ALIASES_FILE", "MATCHES_FILE",
                 "LISTENS_FILE", "LIKES_FILE", "DISLIKES_FILE", "HOME_FILE"):
        monkeypatch.setattr(config, name, tmp_path / f"{name.lower()}.json")
    monkeypatch.setattr(history, "HISTORY_FILE", tmp_path / "history.json")
    monkeypatch.setattr(spotify_embed, "fetch", w.fetch)
    monkeypatch.setattr(ytmusic, "search", w.search)
    monkeypatch.setattr(ytmusic, "enabled", lambda: True)
    monkeypatch.setattr(ytmusic, "retry_after", lambda max_age=300: None)
    monkeypatch.setattr(ytmusic, "radio", lambda v, limit=50: [])
    monkeypatch.setattr(streamer, "prefetch", lambda ids: len(ids))
    spotify_home.reset()
    yield w
    ev = home._running
    if ev is not None:
        ev.wait(5)
    spotify_home.reset()


@pytest.fixture
def client(world):
    return app.app.test_client()


def work(n=10_000, now=NOW, extra=()):
    """Run the worker until it has nothing to do (or `n` steps); how many it took."""
    for k in range(n):
        if not spotify_home.step(extra, now=now):
            return k
    return n


def home_doc():
    home._file.save({"generated_at": 1.0, "next_at": 9e12, "source": "fresh", "reason": None, "ytm": True,
                     "seeds": 1, "shelves": []})


def no_network(world):
    world.fetched.clear()
    world.searched.clear()
    return lambda: not world.fetched and not world.searched


# ---------- the embed page ----------

def test_parse_keeps_order_artists_length_and_explicit():
    songs = [song(3, ["Tyler, The Creator", "Guest"]), song(1), song(2)]
    p = spotify_embed.parse(page(GLOBAL, songs), GLOBAL)
    assert p["title"] == "Top 50 - Global" and p["image"].startswith("https://i.scdn.co/image/")
    assert [t["id"] for t in p["tracks"]] == [sid(3), sid(1), sid(2)]
    assert p["tracks"][0] == {"id": sid(3), "title": "Tune Number 3", "artists": ["Tyler, The Creator", "Guest"],
                              "duration": 200, "explicit": False}
    assert p["tracks"][2]["explicit"] is True


@pytest.mark.parametrize("body", [
    b"<html>nothing</html>", b'<script id="__NEXT_DATA__" type="application/json">{oops</script>',
    b'<script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"status":404}}}</script>',
    page(GLOBAL, []), page("0" * 22, [song(1)]), page(GLOBAL, [song(1)], type="album")])
def test_parse_refuses_anything_but_that_playlist(body):
    with pytest.raises(ValueError):
        spotify_embed.parse(body, GLOBAL)


def test_parse_skips_rows_that_are_not_songs_and_foreign_images():
    raw = page(GLOBAL, [song(1), song(2)], coverArt={"sources": [{"url": "https://evil.test/x.jpg"}]}).decode()
    raw = raw.replace(f"spotify:track:{sid(1)}", "spotify:episode:" + sid(1))
    p = spotify_embed.parse(raw.encode(), GLOBAL)
    assert [t["id"] for t in p["tracks"]] == [sid(2)] and p["image"] is None


# ---------- strict links ----------

@pytest.mark.parametrize("over", [
    {"channel": "Someone Else", "artists": [{"name": "Someone Else", "id": None}]},  # a cover
    {"title": "Tune Number 1 (Live)"}, {"title": "Tune Number 1 (Sped Up)"}, {"title": "Other Thing Entirely"},
    {"duration": 260}, {"id": "sc:123"}])
def test_an_unsure_result_is_not_a_link(world, over):
    q = {"title": "Tune Number 1", "artist": "Singer 1", "duration": 200}
    assert yt_links.find(q, lambda text, limit: [world.result(1)])[0]["id"] == vid(1)
    assert yt_links.find(q, lambda text, limit: [world.result(1, **over)]) is None


def test_explicit_version_preferred(world):
    q = {"title": "Tune Number 1", "artist": "Singer 1", "duration": 200, "explicit": True}
    found = [world.result(1), world.result(1, id=vid(9), explicit=True)]
    assert yt_links.find(q, lambda text, limit: found)[0]["id"] == vid(9)


# ---------- the worker ----------

def test_chart_top_ten_first_and_one_request_per_step(world):
    for k in range(11):
        before = len(world.fetched) + len(world.searched)
        assert spotify_home.step(now=NOW)
        assert len(world.fetched) + len(world.searched) == before + 1
    assert world.fetched == [GLOBAL] and len(world.searched) == 10
    shelf = charts.home_shelf()
    assert [t["id"] for t in shelf["items"]] == [vid(n) for n in range(1, 11)]


def test_worker_is_bounded_and_idles_when_done(world):
    steps = work()
    assert steps < 200  # the same 12 songs everywhere are linked once
    assert len(world.fetched) == len(set(world.fetched)) == 1 + spotify_home.PLAYLISTS
    assert len(world.searched) == 12
    assert not spotify_home.step(now=NOW + 60)
    work(now=NOW + spotify_home.CHART_TTL + 1)
    assert world.fetched.count(GLOBAL) == 2 and len(world.fetched) == spotify_home.PLAYLISTS + 2


def test_long_playlists_are_capped(world):
    world.songs[GLOBAL] = [song(n) for n in range(1, 101)]
    work()
    assert len(spotify_home.songs(GLOBAL)) == spotify_home.SONGS_MAX == 50


def test_429_pauses_linking_and_is_not_a_miss(world, monkeypatch):
    world.yt_error = RuntimeError("Server returned HTTP 429: Too Many Requests.")
    monkeypatch.setattr(ytmusic, "retry_after", lambda max_age=300: 900)
    work()
    assert len(world.searched) == 1
    world.yt_error = None
    assert not spotify_home.step(now=NOW + 800)
    work(now=NOW + 901)
    assert len(charts.home_shelf()["items"]) == 10


def test_a_song_nothing_matches_is_left_out_and_ranks_keep_spotifys_numbers(world):
    world.songs[GLOBAL] = [song(1), song(0), song(3)]
    work()
    items = charts.home_shelf()["items"]
    assert [(t["rank"], t["id"]) for t in items] == [(1, vid(1)), (3, vid(3))]
    n = len(world.searched)
    work(now=NOW + 60)
    assert len(world.searched) == n  # the miss is remembered


def test_links_survive_a_restart(world, monkeypatch):
    work()
    spotify_home.flush()
    ask = no_network(world)
    spotify_home.reset()
    for f in (spotify_home._file, yt_links._file):
        f._cache = None
    assert len(charts.home_shelf()["items"]) == 10 and ask()
    assert not spotify_home.step(now=NOW)


def test_an_outage_keeps_the_stored_copy(world):
    work()
    world.down = requests.ConnectionError("down")
    later = NOW + spotify_home.MOOD_TTL + 1
    world.fetched.clear()
    work(now=later)
    assert 0 < len(world.fetched) <= 2  # backs off instead of asking for every playlist
    assert len(charts.home_shelf()["items"]) == 10 and tiles.load()


# ---------- what the clients read ----------

def test_chart_item_has_spotify_names_and_youtube_audio(world):
    work()
    t = charts.home_shelf()["items"][1]
    assert t["id"] == vid(2) and t["source"] == "yt" and t["rank"] == 2
    assert t["title"] == "Tune Number 2" and t["channel"] == "Singer 2" and t["explicit"] is True
    assert t["artists"] == [{"name": "Singer 2", "id": "UC" + f"{2:022d}"}]
    assert t["origin_id"] == "sp:" + sid(2) and t["spotify_url"] == f"https://open.spotify.com/track/{sid(2)}"


def test_every_read_is_network_free_and_playable(world, client):
    work()
    home_doc()
    ask = no_network(world)
    shelves = {s["id"]: s for s in client.get("/api/home").get_json()["shelves"]}
    chart, moods = shelves["charts"], shelves["moods"]
    assert chart["title"] == "Spotify charts" and chart["source"] == "spotify" and chart["playlist_id"] == GLOBAL
    assert moods["title"] == "Spotify moods & genres" and moods["source"] == "spotify"
    body = client.get(f"/api/playlist/{GLOBAL}").get_json()
    assert body["title"] == "Top 50 - Global" and body["author"] == "Spotify" and body["track_count"] == 12
    assert body["url"] == f"https://open.spotify.com/playlist/{GLOBAL}"
    assert [t["id"] for t in body["tracks"]] == [vid(n) for n in range(1, 13)]
    assert client.get("/api/tiles").get_json() == moods["items"]
    for tile in moods["items"]:
        assert app.MOOD_PARAMS.match(tile["params"]) and tile["art"].startswith("https://i.scdn.co/")
        mood = client.get("/api/mood", query_string={"params": tile["params"]}).get_json()
        assert mood["title"] == tile["label"] and mood["playlists"]
        for p in mood["playlists"]:
            tracks = client.get(f"/api/playlist/{p['id']}").get_json()["tracks"]
            assert tracks and all(app.VIDEO_ID.match(t["id"]) for t in tracks)
    sections = client.get("/api/moods").get_json()["sections"]
    assert [s["title"] for s in sections] == ["Moods & moments", "Genres"]
    doc = client.get("/api/charts").get_json()
    assert doc["source"] == "spotify" and doc["sections"][0]["playlist_id"] == GLOBAL
    assert ask()


def test_cold_reads_ask_nothing_and_offer_no_search_tiles(world, client):
    home_doc()
    body = client.get("/api/home").get_json()
    assert not {"charts", "moods"} & {s["id"] for s in body["shelves"]}
    assert client.get("/api/tiles").get_json() == []
    assert client.get("/api/moods").get_json()["sections"] == []
    assert client.get("/api/charts").get_json()["sections"] == []
    r = client.get(f"/api/playlist/{GLOBAL}")
    assert r.status_code == 200 and r.get_json()["tracks"] == []
    assert not world.fetched and not world.searched


def test_home_is_stale_while_the_first_songs_are_on_their_way(world, client, monkeypatch):
    home_doc()
    monkeypatch.setattr(spotify_home, "_started", True)
    assert client.get("/api/home").get_json()["stale"] is True
    work(now=time.time())
    assert client.get("/api/home").get_json()["stale"] is False


def test_blocked_artists_stay_hidden_everywhere(world, client):
    work()
    home_doc()
    blocklist.add(None, "Singer 1")
    chart = client.get(f"/api/playlist/{GLOBAL}").get_json()["tracks"]
    assert [t["id"] for t in chart][0] == vid(2)
    shelf = next(s for s in client.get("/api/home").get_json()["shelves"] if s["id"] == "charts")
    assert shelf["items"][0]["rank"] == 2 and len(shelf["items"]) == 10


def test_a_manual_fix_wins(world):
    work()
    matching.remember("sp:" + sid(1), world.result(77), None, manual=True)
    assert charts.home_shelf()["items"][0]["id"] == vid(77)


def test_country_setting_other_countries_and_bad_codes(world, client):
    settings.update({"charts_country": "us"})
    work()
    us = spotify_home.CHARTS["US"][1]
    assert world.fetched[0] == us and GLOBAL not in world.fetched
    assert charts.home_shelf()["playlist_id"] == us and charts.home_shelf()["name"] == "United States"
    world.fetched.clear()
    body = client.get("/api/charts?country=de").get_json()  # asked for, fetched by the worker, never by the request
    assert body["country"] == "DE" and body["sections"] == [] and body["stale"] is True and not world.fetched
    work()
    assert client.get("/api/charts?country=DE").get_json()["sections"][0]["items"]
    assert client.get("/api/charts?country=USA").status_code == 400
    r = client.get("/api/charts?country=AQ")
    assert r.status_code == 400 and "US" in r.get_json()["countries"]
    settings.update({"charts_country": "AQ"})  # Spotify has no chart there: the global one, under its own name
    work()
    assert charts.home_shelf()["name"] == "Global"


# ---------- the switch ----------

def test_on_by_default_without_spotify_search(world):
    assert settings.get("spotify_web") is False and spotify_home.enabled()


def test_spotify_turned_off_means_no_requests_and_nothing_served(world, client):
    work()
    home_doc()
    for change in ({"spotify_home": False}, {"spotify_home": None, "spotify_web": False}):
        settings.update(change)
        ask = no_network(world)
        assert not spotify_home.enabled() and not spotify_home.step(now=NOW + 1e6) and ask()
        assert not {"charts", "moods"} & {s["id"] for s in client.get("/api/home").get_json()["shelves"]}
        assert client.get("/api/tiles").get_json() == []
        assert client.get(f"/api/playlist/{GLOBAL}").status_code == 404
        assert client.get("/api/charts").status_code == 404
    settings.update({"spotify_home": True})  # said outright: on, whatever the search source is set to
    assert spotify_home.enabled()


def test_home_songs_of_other_providers_are_linked_with_spotify_off(world, client):
    """Linking them asks YouTube Music only: it has nothing to do with Spotify's playlists."""
    settings.update({"spotify_home": False})
    home_doc()
    likes.add(foreign(1, "sc"))
    likes.add(foreign(2, "ap"))
    work(extra=home.foreign())
    assert not world.fetched and len(world.searched) == 2
    body = client.get("/api/home").get_json()
    assert [s["id"] for s in body["shelves"]] == ["liked"] and body["links"] == {"sc:1": vid(1), "ap:2": vid(2)}


def test_home_is_stale_while_its_own_songs_are_being_linked(world, client, monkeypatch):
    settings.update({"spotify_home": False})
    home_doc()
    likes.add(foreign(1, "sc"))
    assert client.get("/api/home").get_json()["stale"] is False  # no worker: nothing would come
    monkeypatch.setattr(spotify_home, "_started", True)
    assert client.get("/api/home").get_json()["stale"] is True
    work(now=time.time(), extra=home.foreign())
    assert client.get("/api/home").get_json()["stale"] is False


@pytest.mark.parametrize("web_off, home_env, stored, on", [
    (False, None, {}, True), (True, None, {}, False), (True, True, {}, True), (False, False, {}, False),
    (True, None, {"spotify_web": True}, True), (False, True, {"spotify_web": False}, True),
    (False, False, {"spotify_home": True}, True)])
def test_the_environments_outright_off_counts_too(world, monkeypatch, web_off, home_env, stored, on):
    monkeypatch.setattr(config, "SPOTIFY_WEB_OFF", web_off)
    monkeypatch.setattr(config, "SPOTIFY_HOME", home_env)
    if stored:
        settings.update(stored)
    assert spotify_home.enabled() is on


def test_youtube_ids_and_moods_never_reach_the_old_catalogue(world, client, monkeypatch):
    def refuse(*a, **k):
        raise AssertionError("YouTube Music's own moods / charts were asked")
    for name in ("moods", "mood_playlists"):
        monkeypatch.setattr(ytmusic, name, refuse)
    assert client.get("/api/mood", query_string={"params": "ggMPOchill0000"}).status_code == 404
    assert client.get("/api/mood", query_string={"params": "<script>"}).status_code == 400


# ---------- Home's other songs ----------

def foreign(n, source="sp"):
    return {"id": f"{source}:{sid(n) if source == 'sp' else n}", "title": f"Tune Number {n}", "channel": f"Singer {n}",
            "duration": 200}


def test_home_plays_the_youtube_song_and_never_rewrites_what_is_stored(world, client):
    home_doc()
    for t in (foreign(1), foreign(2, "sc"), foreign(3, "ap"), world.result(4)):
        likes.add(t)
    stored = config.LIKES_FILE.read_bytes()
    liked = next(s for s in client.get("/api/home").get_json()["shelves"] if s["id"] == "liked")
    assert [t["id"] for t in liked["items"]] == [vid(4)]  # nothing that would have to be looked up on a tap
    assert {t["id"] for t in home.foreign()} == {foreign(1)["id"], "sc:2", "ap:3"}
    work(extra=home.foreign())
    body = client.get("/api/home").get_json()
    liked = next(s for s in body["shelves"] if s["id"] == "liked")
    assert [t["id"] for t in liked["items"]] == [vid(4), vid(3), vid(2), vid(1)]
    assert liked["items"][1]["origin_id"] == "ap:3"
    assert body["links"] == {foreign(1)["id"]: vid(1), "sc:2": vid(2), "ap:3": vid(3)}
    assert config.LIKES_FILE.read_bytes() == stored


def test_an_old_like_is_linked_however_many_youtube_likes_came_after(world):
    likes.add(foreign(1, "sc"))
    for n in range(home.FOREIGN_MAX + 5):
        likes.add(world.result(1000 + n))
    assert [t["id"] for t in home.foreign()] == ["sc:1"]


@pytest.mark.parametrize("source", ["sp", "ap", "sc"])
def test_a_kept_song_of_a_live_provider_is_linked_all_the_same(world, client, source):
    """In history it may have no library copy, and a client with "play from library" off would ask the provider."""
    home_doc()
    t = foreign(5, source)
    history.add({**t, "file": "x.opus", "nd_id": None})
    likes.add(t)
    assert [x["id"] for x in home.foreign()] == [t["id"]]
    assert not any(s["id"] == "liked" for s in client.get("/api/home").get_json()["shelves"])
    work(extra=home.foreign())
    body = client.get("/api/home").get_json()
    assert next(s for s in body["shelves"] if s["id"] == "liked")["items"][0]["id"] == vid(5)
    assert body["links"] == {t["id"]: vid(5)}


def test_moods_and_genres_start_before_a_long_list_of_likes(world):
    extra = [foreign(n, "sc") for n in range(100, 400)]
    k = 0
    while len(spotify_home.categories()) < len(spotify_home.CATEGORIES):
        assert spotify_home.step(extra, now=NOW)
        k += 1
    assert k <= 1 + 10 + spotify_home.EXTRA_FIRST + 12 * (1 + spotify_home.MOOD_FIRST)
    work(extra=extra)
    assert sum(yt_links.get(t["id"]) is not None for t in extra) == 300


def test_a_retired_providers_saved_song_stays_itself_on_home(world, client):
    home_doc()
    history.add({"id": "mc:5", "title": "Tune Number 5", "channel": "Singer 5", "duration": 200, "file": "x.opus"})
    likes.add(foreign(5, "mc"))
    likes.add(foreign(6, "nd"))
    assert home.foreign() == []
    liked = next(s for s in client.get("/api/home").get_json()["shelves"] if s["id"] == "liked")
    assert [t["id"] for t in liked["items"]] == ["nd:6", "mc:5"]


def test_a_disliked_original_stays_off_home(world, client):
    import recommend
    home_doc()
    likes.add(foreign(1))
    work(extra=home.foreign())
    recommend.dislike(foreign(1))
    assert not any(s["id"] == "liked" for s in client.get("/api/home").get_json()["shelves"])


def test_old_links_are_pruned_and_links_are_capped(world, monkeypatch):
    work(extra=[foreign(400)])
    monkeypatch.setattr(yt_links, "LINKS_MAX", 5)
    yt_links.prune({"sp:" + sid(1)}, NOW + yt_links.KEEP + 1)
    assert set(yt_links._file.load()) == {"sp:" + sid(1)}


def test_the_listen_log_feeds_links_for_recent_plays(world):
    listens._file.save([{**foreign(8, "sc"), "played_s": 200, "started_at": int(NOW), "ended_at": int(NOW) + 200,
                         "counted": True}])
    assert [t["id"] for t in home.foreign()] == ["sc:8"]
