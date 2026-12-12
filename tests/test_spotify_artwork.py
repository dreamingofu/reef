"""GET /api/artwork/spotify (spotify_artwork_api.py) over the real SpotifyCatalog source (sources/spotify_catalog.py),
offline with a fake session: track / album / artist matches and their provenance, conservative matching, invalid
requests, image URL checks, off / timeout / malformed answers, caches, single-flight, the busy bound and clear /
off fencing. Every request goes through the blueprint registered on app.app."""
import base64
import json
import threading
import time

import pytest
import requests
from requests.cookies import RequestsCookieJar

import app
import settings
import sources
from sources import spotify_catalog as sp

TID, TID2, TID3 = "4PTG3Z6ehGkBFwjybzWkR8", "7GhIk7Il098yCjg4BQjzvb", "0V3wPSX9ygBnCm8psDIegu"
AID, AID2 = "6N9PS4QXF1D0OWPk0Sxtb4", "1DFixLWuPkv3KT3TnV35m3"
RID, RID2 = "0gxyHStUsqpMadRV0Di1Qt", "3fMbdgg4jU18AjLCKBhRSm"
HASH, HASH2 = "15ebbedaacef61af244262a8", "0a1b2c3d4e5f60718293a4b5"
COVER = f"https://i.scdn.co/image/ab67616d0000b273{HASH}"           # 640 px
COVER_MAX = f"https://i.scdn.co/image/ab67616d000082c1{HASH}"       # what is answered
COVER2 = f"https://i.scdn.co/image/ab67616d0000b273{HASH2}"
COVER2_MAX = f"https://i.scdn.co/image/ab67616d000082c1{HASH2}"
PORTRAIT_640 = f"https://i.scdn.co/image/ab6761610000e5eb{HASH}"
PORTRAIT_160 = f"https://i.scdn.co/image/ab6761610000f178{HASH}"
PAGE = ('<html><script id="appServerConfig" type="text/plain">'
        + base64.b64encode(json.dumps({"clientVersion": "1.2.3.abc"}).encode()).decode() + "</script></html>")
URL = "/api/artwork/spotify"
FIELDS = {"provider", "kind", "id", "title", "artist", "image_url", "spotify_url"}


def track(tid=TID, name="Never Gonna Give You Up", artists=("Rick Astley",), album="Whenever You Need Somebody",
          cover=COVER, ms=213573, explicit=False, uri=None):
    album_obj = {"name": album, "uri": f"spotify:album:{AID}"}
    if cover is not None:
        album_obj["coverArt"] = {"sources": [{"url": cover, "width": 640, "height": 640}]}
    return {"__typename": "Track", "id": tid, "uri": uri or f"spotify:track:{tid}", "name": name,
            "artists": {"items": [{"profile": {"name": a}} for a in artists]}, "albumOfTrack": album_obj,
            "duration": {"totalMilliseconds": ms}, "contentRating": {"label": "EXPLICIT" if explicit else "NONE"}}


def album(aid=AID, name="Whenever You Need Somebody", artists=("Rick Astley",), cover=COVER, uri=None):
    out = {"__typename": "Album", "uri": uri or f"spotify:album:{aid}", "name": name,
           "artists": {"items": [{"profile": {"name": a}} for a in artists]}}
    if cover is not None:
        out["coverArt"] = {"sources": [{"url": cover, "width": 640, "height": 640}]}
    return out


def artist(rid=RID, name="Rick Astley", images=(PORTRAIT_160, PORTRAIT_640), uri=None):
    sizes = {PORTRAIT_160: 160}
    return {"__typename": "Artist", "uri": uri or f"spotify:artist:{rid}", "profile": {"name": name},
            "visuals": {"avatarImage": {"sources": [{"url": u, "width": sizes.get(u, 640), "height": sizes.get(u, 640)}
                                                    for u in images]}}}


def search(tracks=(), albums=(), artists=()):
    return {"data": {"searchV2": {"tracksV2": {"items": [{"item": {"data": t}} for t in tracks]},
                                  "albumsV2": {"items": [{"data": a} for a in albums]},
                                  "artists": {"items": [{"data": r} for r in artists]}}}}


class Resp:
    def __init__(self, status=200, body=b"", headers=None):
        self.status_code, self.url, self.history = status, "", []
        self._body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.headers = headers or {}

    def iter_content(self, size):
        for i in range(0, len(self._body), size):
            yield self._body[i:i + size]

    def close(self):
        pass


class FakeSession:
    """Answers by URL prefix; an answer may be a Resp, an Exception to raise or a callable returning either."""

    def __init__(self, query):
        self.query = query
        self.cookies = RequestsCookieJar()
        self.calls = []
        self.lock = threading.Lock()

    def request(self, method, url, headers=None, data=None, **kw):
        with self.lock:
            self.calls.append((method, url, data))
        if url == "https://open.spotify.com/":
            self.cookies.set("sp_t", "device-123", domain=".spotify.com")
            a = Resp(body=PAGE.encode())
        elif url.startswith("https://open.spotify.com/api/token"):
            a = Resp(body={"accessToken": "AT", "isAnonymous": True, "clientId": "cid",
                           "accessTokenExpirationTimestampMs": 9e12})
        elif url.startswith("https://clienttoken.spotify.com/"):
            a = Resp(body={"response_type": "RESPONSE_GRANTED_TOKEN_RESPONSE",
                           "granted_token": {"token": "CT", "expires_after_seconds": 1209600}})
        elif url.startswith("https://api-partner.spotify.com/"):
            a = self.query(json.loads(data)) if callable(self.query) else self.query
        else:
            raise AssertionError(f"unexpected request {method} {url}")
        if isinstance(a, Exception):
            raise a
        if not isinstance(a, Resp):
            a = Resp(body=a)
        a.url = url
        return a

    def queries(self):
        with self.lock:
            return [json.loads(c[2]) for c in self.calls if c[1].startswith("https://api-partner.spotify.com/")]


@pytest.fixture
def on(monkeypatch):
    """The spotify_web flag (registered, on); flip `on["on"]` to turn it off."""
    state = {"on": True}
    monkeypatch.setitem(settings.SCHEMA, sp.FLAG, {"type": "bool", "default": lambda: state["on"], "label": "",
                                                   "help": ""})
    monkeypatch.setattr(sp.time, "sleep", lambda s: None)
    return state


@pytest.fixture
def fake(on, monkeypatch):
    """The real SOURCE behind the registered route, with a fake session; `fake.query` is the GraphQL answer."""
    session = FakeSession(search(tracks=[track()], albums=[album()], artists=[artist()]))
    monkeypatch.setattr(sp.SOURCE, "_session", session)
    sp.SOURCE.clear()
    yield session
    sp.SOURCE.clear()


@pytest.fixture
def client():
    return app.app.test_client()


def get(client, **params):
    return client.get(URL, query_string=params)


def ok_track(client, **over):
    return get(client, **{"kind": "track", "title": "Never Gonna Give You Up", "artist": "Rick Astley", **over})


def wait_for(cond, timeout=5):
    end = time.monotonic() + timeout
    while not cond():
        assert time.monotonic() < end, "timed out"
        threading.Event().wait(0.005)


# ---------- the route ----------

def test_the_route_is_registered_on_the_app():
    rules = {r.rule: r.endpoint for r in app.app.url_map.iter_rules()}
    assert rules[URL] == "spotify_artwork.spotify_artwork"
    assert {r.rule for r in app.app.url_map.iter_rules() if r.endpoint == "spotify_artwork.spotify_artwork"} == {URL}


def test_track_match_and_provenance(client, fake):
    r = ok_track(client)
    assert r.status_code == 200 and r.headers["Cache-Control"] == "no-store"
    assert r.get_json() == {"provider": "spotify", "kind": "track", "id": TID, "title": "Never Gonna Give You Up",
                            "artist": "Rick Astley", "image_url": COVER_MAX,
                            "spotify_url": f"https://open.spotify.com/track/{TID}"}
    (q,) = fake.queries()
    assert q["operationName"] == "searchDesktop" and q["extensions"]["persistedQuery"]["sha256Hash"] == sp.SEARCH_HASH
    assert q["variables"]["searchTerm"] == "Never Gonna Give You Up Rick Astley"
    assert q["variables"]["limit"] == sp.ARTWORK_LIMIT


def test_album_match_is_the_album_cover(client, fake):
    fake.query = search(tracks=[track()], albums=[album(aid=AID2, name="Other", cover=COVER2), album()])
    r = get(client, kind="album", title="Whenever You Need Somebody", artist="Rick Astley")
    assert r.status_code == 200
    assert r.get_json() == {"provider": "spotify", "kind": "album", "id": AID, "title": "Whenever You Need Somebody",
                            "artist": "Rick Astley", "image_url": COVER_MAX,
                            "spotify_url": f"https://open.spotify.com/album/{AID}"}


def test_artist_match_is_the_largest_portrait(client, fake):
    r = get(client, kind="artist", title="Rick Astley")
    assert r.status_code == 200
    assert r.get_json() == {"provider": "spotify", "kind": "artist", "id": RID, "title": "Rick Astley",
                            "artist": "Rick Astley", "image_url": PORTRAIT_640,
                            "spotify_url": f"https://open.spotify.com/artist/{RID}"}
    assert fake.queries()[0]["variables"]["searchTerm"] == "Rick Astley"


def test_an_album_cover_never_poses_as_an_artists_portrait(client, fake):
    fake.query = search(tracks=[track()], albums=[album()], artists=[artist(images=(COVER,))])
    assert get(client, kind="artist", title="Rick Astley").status_code == 404


def test_an_artist_without_a_portrait_is_no_match_even_beside_a_namesake_with_one(client, fake):
    fake.query = search(artists=[artist(images=()), artist(rid=RID2)])
    assert get(client, kind="artist", title="Rick Astley").status_code == 404


# ---------- matching ----------

@pytest.mark.parametrize("title,name", [
    ("  never   gonna GIVE you up ", "RICK ASTLEY - Topic"),
    ("Never Gonna Give You Up (Official Video)", "Rick Astley"),
    ("Never Gonna Give You Up [Official Music Video]", "Rick Astley"),
    ("Never Gonna Give You Up - Official Audio", "rick astley"),
])
def test_case_whitespace_topic_and_official_display_suffixes(client, fake, title, name):
    assert ok_track(client, title=title, artist=name).status_code == 200


def test_unicode_is_compared_nfkc_and_casefolded(client, fake):
    fake.query = search(tracks=[track(name="Hoppípolla", artists=("Sigur Rós",)),
                                track(tid=TID2, name="Crazy in Love", artists=("Beyoncé",), cover=COVER2)])
    r = ok_track(client, title="Hoppípolla", artist="SIGUR RÓS")  # decomposed í, upper-case Ó
    assert r.status_code == 200 and r.get_json()["title"] == "Hoppípolla" and r.get_json()["artist"] == "Sigur Rós"
    r = ok_track(client, title="ＣＲＡＺＹ ＩＮ ＬＯＶＥ", artist="ＢＥＹＯＮＣÉ")  # full-width
    assert r.status_code == 200 and r.get_json()["id"] == TID2
    assert ok_track(client, title="Hoppipolla", artist="Sigur Ros").status_code == 404  # accents stay


@pytest.mark.parametrize("spotify,asked", [
    ("Never Gonna Give You Up - Live", "Never Gonna Give You Up"),
    ("Never Gonna Give You Up - Remastered 2009", "Never Gonna Give You Up"),
    ("Never Gonna Give You Up (Remix)", "Never Gonna Give You Up"),
    ("Never Gonna Give You Up - Radio Edit", "Never Gonna Give You Up"),
    ("Never Gonna Give You Up (Acoustic Version)", "Never Gonna Give You Up"),
    ("Never Gonna Give You Up", "Never Gonna Give You Up - Live"),
    ("Never Gonna Give You Up", "Never Gonna Give You Up (2022 Remaster)"),
    ("Never Gonna Give You Up (feat. Someone)", "Never Gonna Give You Up"),
    ("Never Gonna Give You Up", "Never Gonna Give You Up (feat. Someone)"),
    ("Never Gonna Give You Up (with Someone)", "Never Gonna Give You Up"),
    ("Never Gonna Give You Up (Official Video) - Live", "Never Gonna Give You Up"),
])
def test_versions_and_feat_groups_are_the_recordings_identity(client, fake, spotify, asked):
    fake.query = search(tracks=[track(name=spotify)])
    assert ok_track(client, title=asked).status_code == 404


def test_the_same_feat_group_on_both_sides_matches(client, fake):
    fake.query = search(tracks=[track(name="Song (feat. B)", artists=("A", "B"))])
    assert ok_track(client, title="Song (feat. B)", artist="A").status_code == 200


@pytest.mark.parametrize("asked,code", [
    ("A", 200), ("A, B", 200), ("B & A", 200), ("A feat. B", 200), ("a; b", 200),
    ("B", 404), ("A & C", 404), ("A, B, C", 404), ("Another", 404),
])
def test_artist_identity(client, fake, asked, code):
    fake.query = search(tracks=[track(name="Song", artists=("A", "B"))])
    assert ok_track(client, title="Song", artist=asked).status_code == code


def test_a_title_match_by_another_artist_is_no_match(client, fake):
    fake.query = search(tracks=[track(artists=("Someone Else",))])
    assert ok_track(client).status_code == 404


def test_two_different_recordings_are_ambiguous(client, fake):
    fake.query = search(tracks=[track(), track(tid=TID2, album="Greatest Hits", cover=COVER2)])
    assert ok_track(client).status_code == 404


@pytest.mark.parametrize("other", [
    {"album": "Greatest Hits"},                       # another release, same picture
    {"ms": 213573 + 5000},                            # another edit / length
    {"explicit": True},                               # explicit vs clean
    {"artists": ("Rick Astley", "Someone")},          # another credit
])
def test_a_shared_image_never_hides_two_different_identities(client, fake, other):
    fake.query = search(tracks=[track(), track(tid=TID2, **other)])
    assert ok_track(client).status_code == 404


def test_namesake_artists_are_ambiguous_even_with_one_picture(client, fake):
    fake.query = search(artists=[artist(), artist(rid=RID2)])
    assert get(client, kind="artist", title="Rick Astley").status_code == 404


def test_namesake_albums_by_one_artist_with_two_covers_are_ambiguous(client, fake):
    fake.query = search(albums=[album(), album(aid=AID2, cover=COVER2)])
    assert get(client, kind="album", title="Whenever You Need Somebody", artist="Rick Astley").status_code == 404


def test_one_recording_listed_twice_is_one_match(client, fake):
    fake.query = search(tracks=[track(), track(), track(tid=TID2, ms=213573 + 400)])
    r = ok_track(client)
    assert r.status_code == 200 and r.get_json()["id"] == TID  # Spotify's first


def test_album_and_duration_tell_editions_apart(client, fake):
    fake.query = search(tracks=[track(), track(tid=TID2, album="Greatest Hits", cover=COVER2, ms=200000)])
    r = ok_track(client, album="greatest hits")
    assert r.status_code == 200 and (r.get_json()["id"], r.get_json()["image_url"]) == (TID2, COVER2_MAX)
    r = ok_track(client, duration="212")
    assert r.status_code == 200 and r.get_json()["id"] == TID
    assert ok_track(client, album="Whenever You Need Somebody", duration="200").status_code == 404
    assert ok_track(client, album="Some Other Album").status_code == 404
    assert ok_track(client, duration="230").status_code == 404


def test_known_track_id_asks_get_track(client, fake):
    fake.query = {"data": {"trackUnion": {**{k: v for k, v in track().items() if k != "artists"},
                                          "firstArtist": {"items": [{"profile": {"name": "Rick Astley"}}]},
                                          "otherArtists": {"items": []}}}}
    r = ok_track(client, id=TID)
    assert r.status_code == 200 and r.get_json()["id"] == TID
    (q,) = fake.queries()
    assert q["operationName"] == "getTrack" and q["variables"] == {"uri": f"spotify:track:{TID}"}
    assert ok_track(client, id=TID, title="Another Song").status_code == 404  # the id's song isn't the one named


def test_known_track_id_answered_with_another_song_is_never_kept(client, fake):
    fake.query = {"data": {"trackUnion": track(tid=TID2)}}
    r = ok_track(client, id=TID)
    assert r.status_code == 503 and r.get_json()["error"] == "spotify_unavailable"
    fake.query = {"data": {"trackUnion": {"__typename": "NotFound"}}}
    assert ok_track(client, id=TID3).status_code == 404


def test_known_album_or_artist_id_must_be_in_the_one_search(client, fake):
    assert get(client, kind="album", title="Whenever You Need Somebody", artist="Rick Astley",
               id=AID).status_code == 200
    assert get(client, kind="album", title="Whenever You Need Somebody", artist="Rick Astley",
               id=AID2).status_code == 404
    assert get(client, kind="artist", title="Rick Astley", id=RID).status_code == 200
    assert get(client, kind="artist", title="Rick Astley", id=RID2).status_code == 404
    assert len(fake.queries()) == 4 and {q["operationName"] for q in fake.queries()} == {"searchDesktop"}


@pytest.mark.parametrize("item,kind,params", [
    (track(uri=f"spotify:track:{TID2}"), "track", {}),                     # id and uri disagree
    (track(uri=f"spotify:album:{TID}"), "track", {}),                      # uri of another kind
    (track(tid="tooShort"), "track", {}),
    (album(uri=f"spotify:track:{AID}"), "album", {}),
    (artist(uri=f"spotify:album:{RID}"), "artist", {}),
])
def test_items_with_inconsistent_ids_are_dropped(client, fake, item, kind, params):
    fake.query = search(tracks=[item] if kind == "track" else [], albums=[item] if kind == "album" else [],
                        artists=[item] if kind == "artist" else [])
    title = {"track": "Never Gonna Give You Up", "album": "Whenever You Need Somebody", "artist": "Rick Astley"}[kind]
    assert get(client, kind=kind, title=title, artist="Rick Astley").status_code == 404


@pytest.mark.parametrize("cover", [
    None,                                                                   # no art at all
    f"http://i.scdn.co/image/ab67616d0000b273{HASH}",
    f"https://i.scdn.co:8443/image/ab67616d0000b273{HASH}",
    f"https://user@i.scdn.co/image/ab67616d0000b273{HASH}",
    f"https://i.scdn.co/image/ab67616d0000b273{HASH}?x=1",
    f"https://i.scdn.co/image/ab67616d0000b273{HASH}#x",
    f"https://i.scdn.co/image/ab67616d0000b273{HASH.upper()}",
    f"https://i.scdn.co/image/ab67616d0000b273{HASH[:-1]}",
    f"https://i.scdn.co/image/ab67616d0000b273{HASH}/x",
    f"https://evil.example/image/ab67616d0000b273{HASH}",
    f"https://i.scdn.co.evil.example/image/ab67616d0000b273{HASH}",
])
def test_no_art_or_a_malformed_image_url_is_no_match(client, fake, cover):
    fake.query = search(tracks=[track(cover=cover)])
    assert ok_track(client).status_code == 404


@pytest.mark.parametrize("params", [
    {},
    {"kind": "playlist", "title": "x", "artist": "y"},
    {"kind": "track", "artist": "y"},
    {"kind": "track", "title": "   ", "artist": "y"},
    {"kind": "track", "title": "x"},
    {"kind": "album", "title": "x"},
    {"kind": "track", "title": "x" * 201, "artist": "y"},
    {"kind": "track", "title": "x", "artist": "y" * 201},
    {"kind": "track", "title": "x", "artist": "y", "album": "z" * 201},
    {"kind": "track", "title": "x", "artist": "y", "duration": "abc"},
    {"kind": "track", "title": "x", "artist": "y", "duration": "0"},
    {"kind": "track", "title": "x", "artist": "y", "duration": "99999"},
    {"kind": "track", "title": "x", "artist": "y", "duration": "1.5"},
    {"kind": "track", "title": "x", "artist": "y", "duration": "-3"},
    {"kind": "track", "title": "x", "artist": "y", "duration": "٣"},           # an Arabic-Indic digit
    {"kind": "album", "title": "x", "artist": "y", "duration": "x"},                # checked for every kind
    {"kind": "artist", "title": "x", "album": "z" * 201},
    {"kind": "artist", "title": "x", "id": "UCuAXFkgsw1L7xaCfnd5JJOw"},             # a YouTube channel id
    {"kind": "album", "title": "x", "artist": "y", "id": "MPREb_q16Gzaa1WK8"},      # a YouTube Music album id
    {"kind": "track", "title": "x", "artist": "y", "id": "4PTG3Z6ehGkBFwjybzWk-8"},
    {"kind": "track", "title": "x", "artist": "y", "id": TID + "\n"},
])
def test_invalid_requests_are_400_and_ask_nothing(client, fake, params):
    r = get(client, **params)
    assert r.status_code == 400 and r.get_json()["error"] == "invalid_request"
    assert r.headers["Cache-Control"] == "no-store"
    assert fake.calls == []


# ---------- failures ----------

def test_off_is_503_asks_nothing_and_serves_nothing_cached(client, fake, on):
    assert ok_track(client).status_code == 200
    calls = len(fake.calls)
    on["on"] = False
    r = ok_track(client)
    assert r.status_code == 503 and r.get_json()["error"] == "spotify_off" and len(fake.calls) == calls
    with pytest.raises(sp.SourceUnavailable):
        sp.SOURCE.artwork("track", "Never Gonna Give You Up", "Rick Astley")  # the source refuses too
    on["on"] = True
    assert ok_track(client).status_code == 200 and len(fake.calls) == calls


def test_unregistered_flag_is_off(client, fake, monkeypatch):
    monkeypatch.delitem(settings.SCHEMA, sp.FLAG)
    assert ok_track(client).status_code == 503 and fake.calls == []


def test_timeouts_are_503_and_logs_carry_no_query(client, fake, caplog):
    fake.query = requests.Timeout("slow")
    r = ok_track(client, title="Secret Title")
    assert r.status_code == 503 and r.get_json()["error"] == "spotify_unavailable"
    assert len(fake.queries()) == sp.ATTEMPTS
    assert "Secret" not in caplog.text and "AT" not in caplog.text.split()
    fake.query = search(tracks=[track()])
    assert ok_track(client).status_code == 200  # a failure is not cached


@pytest.mark.parametrize("answer", [
    {"data": {}}, {"errors": [{"message": "x"}]}, Resp(body=b"<html>"), Resp(status=404, body=b"{}"),
    Resp(body=b"{" + b" " * (sp.BODY_MAX + 1) + b"}"),
])
def test_unusable_answers_are_503(client, fake, answer):
    fake.query = answer
    assert ok_track(client).status_code == 503


def test_malformed_items_are_skipped(client, fake):
    fake.query = {"data": {"searchV2": {"tracksV2": {"items": [None, 3, "x", {"item": {"data": {"name": 7}}},
                                                               {"item": {"data": track()}}]},
                                        "albumsV2": "nope", "artists": {"items": [[], {"data": None}]}}}}
    assert ok_track(client).status_code == 200
    assert get(client, kind="album", title="x", artist="y").status_code == 404
    assert get(client, kind="artist", title="x").status_code == 404


# ---------- caches, no side effects ----------

def test_matches_and_misses_are_cached(client, fake):
    assert ok_track(client).status_code == 200
    assert ok_track(client, title=" NEVER gonna give you up ").status_code == 200
    assert ok_track(client, title="Unknown").status_code == 404
    assert ok_track(client, title="unknown").status_code == 404
    assert len(fake.queries()) == 2


def test_artwork_touches_no_song_cache_setting_or_source_list(client, fake):
    before = (dict(sources.SOURCES), settings.get(sp.FLAG))
    fake.query = {"data": {"trackUnion": track()}}
    assert ok_track(client, id=TID).status_code == 200
    fake.query = search(tracks=[track()], albums=[album()], artists=[artist()])
    for kind, title in (("track", "Never Gonna Give You Up"), ("album", "Whenever You Need Somebody"),
                        ("artist", "Rick Astley")):
        assert get(client, kind=kind, title=title, artist="Rick Astley").status_code == 200
    assert (dict(sources.SOURCES), settings.get(sp.FLAG)) == before
    assert sp.SOURCE._tracks.data == {} and sp.SOURCE._misses.data == {} and sp.SOURCE._searches.data == {}
    out = sp.SOURCE.search("rick", 5)  # search still asks and maps as before
    assert [t["id"] for t in out] == [f"sp:{TID}"] and len(fake.queries()) == 5


def test_clear_empties_the_artwork_caches(client, fake):
    assert ok_track(client).status_code == 200
    assert ok_track(client, title="Unknown").status_code == 404
    sp.SOURCE.clear()
    assert ok_track(client).status_code == 200 and ok_track(client, title="Unknown").status_code == 404
    assert len(fake.queries()) == 4


# ---------- concurrency ----------

class Gate:
    """A GraphQL answer that holds every query until `open()`, counting those waiting."""

    def __init__(self, answer):
        self.answer, self.event, self.lock, self.waiting = answer, threading.Event(), threading.Lock(), 0

    def __call__(self, payload):
        with self.lock:
            self.waiting += 1
        self.event.wait(10)
        return self.answer

    def open(self):
        self.event.set()


def in_threads(n, fn):
    out, threads = [None] * n, []
    for i in range(n):
        def run(i=i):
            out[i] = fn(i)
        threads.append(threading.Thread(target=run))
        threads[-1].start()
    return out, threads


def join(threads):
    for t in threads:
        t.join(10)
        assert not t.is_alive()


def flight_waiting():
    with sp.SOURCE._lock:
        return sum(f.waiting for f in sp.SOURCE._flights.values())


def test_one_upstream_query_for_many_identical_requests(fake):
    gate = Gate(search(tracks=[track()]))
    fake.query = gate
    out, threads = in_threads(6, lambda i: ok_track(app.app.test_client()))
    wait_for(lambda: gate.waiting == 1 and flight_waiting() == 5)
    gate.open()
    join(threads)
    assert [r.status_code for r in out] == [200] * 6 and len({json.dumps(r.get_json()) for r in out}) == 1
    assert len(fake.queries()) == 1


def test_a_third_lookup_while_two_are_out_is_busy_not_queued(fake):
    gate = Gate(search(tracks=[track(name="T0"), track(tid=TID2, name="T1", cover=COVER2)]))
    fake.query = gate
    out, threads = in_threads(2, lambda i: ok_track(app.app.test_client(), title=f"T{i}"))
    wait_for(lambda: gate.waiting == 2)
    r = ok_track(app.app.test_client(), title="Third")
    assert r.status_code == 503 and r.get_json()["error"] == "busy" and r.headers["Retry-After"] == "5"
    gate.open()
    join(threads)
    assert [x.status_code for x in out] == [200, 200] and len(fake.queries()) == 2
    assert ok_track(app.app.test_client(), title="T0").status_code == 200  # slots are given back


def test_followers_are_bounded(fake, monkeypatch):
    monkeypatch.setattr(sp, "ARTWORK_FOLLOWERS", 1)
    gate = Gate(search(tracks=[track()]))
    fake.query = gate
    out, threads = in_threads(2, lambda i: ok_track(app.app.test_client()))
    wait_for(lambda: gate.waiting == 1 and flight_waiting() == 1)
    r = ok_track(app.app.test_client())
    assert r.status_code == 503 and r.get_json()["error"] == "busy"
    gate.open()
    join(threads)
    assert [x.status_code for x in out] == [200, 200]


def test_followers_that_gave_up_free_their_place(fake, monkeypatch):
    monkeypatch.setattr(sp, "ARTWORK_WAIT", 0.01)
    gate = Gate(search(tracks=[track()]))
    fake.query = gate
    out, threads = in_threads(1, lambda i: ok_track(app.app.test_client()))
    wait_for(lambda: gate.waiting == 1)
    for _ in range(sp.ARTWORK_FOLLOWERS + 2):  # one after another, each times out
        r = ok_track(app.app.test_client())
        assert r.status_code == 503 and r.get_json()["error"] == "spotify_unavailable"
    assert flight_waiting() == 0
    monkeypatch.setattr(sp, "ARTWORK_WAIT", 10)
    monkeypatch.setattr(sp, "ARTWORK_FOLLOWERS", 2)
    more, waiters = in_threads(2, lambda i: ok_track(app.app.test_client()))
    wait_for(lambda: flight_waiting() == 2)
    r = ok_track(app.app.test_client())  # the cap still holds for those waiting at once
    assert r.status_code == 503 and r.get_json()["error"] == "busy"
    gate.open()
    join(threads + waiters)
    assert [x.status_code for x in out + more] == [200] * 3 and flight_waiting() == 0
    assert len(fake.queries()) == 1


def test_an_answer_asked_before_clear_is_neither_served_nor_cached(fake):
    gate = Gate(search(tracks=[track()]))
    fake.query = gate
    out, threads = in_threads(2, lambda i: ok_track(app.app.test_client()))
    wait_for(lambda: gate.waiting == 1 and flight_waiting() == 1)
    sp.SOURCE.clear()
    gate.open()
    join(threads)
    assert [(r.status_code, r.get_json()["error"]) for r in out] == [(503, "spotify_unavailable")] * 2
    assert sp.SOURCE._artworks.data == {} and sp.SOURCE._artwork_misses.data == {}
    fake.query = search(tracks=[track()])
    assert ok_track(app.app.test_client()).status_code == 200 and len(fake.queries()) == 2


def test_a_request_after_clear_never_joins_the_old_lookup(fake):
    gate = Gate(search(tracks=[track()]))
    fake.query = gate
    out, threads = in_threads(1, lambda i: ok_track(app.app.test_client()))
    wait_for(lambda: gate.waiting == 1)
    sp.SOURCE.clear()
    more, threads2 = in_threads(1, lambda i: ok_track(app.app.test_client()))
    wait_for(lambda: gate.waiting == 2)  # its own upstream query, not the old flight
    gate.open()
    join(threads + threads2)
    assert out[0].status_code == 503 and more[0].status_code == 200


def test_turning_off_while_asking_answers_off_and_caches_nothing(fake, on):
    gate = Gate(search(tracks=[track()]))
    fake.query = gate
    out, threads = in_threads(1, lambda i: ok_track(app.app.test_client()))
    wait_for(lambda: gate.waiting == 1)
    on["on"] = False
    gate.open()
    join(threads)
    assert out[0].status_code == 503 and out[0].get_json()["error"] == "spotify_off"
    on["on"] = True
    assert sp.SOURCE._artworks.data == {}
    fake.query = search(tracks=[track()])
    assert ok_track(app.app.test_client()).status_code == 200 and len(fake.queries()) == 2
