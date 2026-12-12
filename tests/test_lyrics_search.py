"""Lyrics fragment search (lyrics_search.py, GET /api/search/lyrics): phrase normalising, verification against
LRCLIB / the lyrics cache, mapping onto the selected source, the time and concurrency bounds, and the route's
contract. Offline: YouTube Music, LRCLIB and the sources are fakes."""
import json
import threading
import time

import pytest

import app
import config
import errors
import lyrics
import lyrics_search as LS
import legacy
import sources
import ytmusic

V1, V2, V3, V4, V5 = "aaaaaaaaaa1", "aaaaaaaaaa2", "aaaaaaaaaa3", "aaaaaaaaaa4", "aaaaaaaaaa5"

SONG_LYRICS = "Never gonna give you up\nNever gonna let you down\nNever gonna run around and desert you"
SYNCED = "[00:01.00]Never gonna give you up\n[00:05.00]Never gonna let you down\n[00:12.00]Never gonna run around"


def ytm(vid, title="Never Gonna Give You Up", artist="Rick Astley", duration=213, album="Whenever You Need Somebody"):
    return {"id": vid, "title": title, "channel": artist, "artists": [{"name": artist, "id": None}], "album": album,
            "album_id": None, "duration": duration, "thumb": f"https://i.ytimg.com/vi/{vid}/mqdefault.jpg",
            "explicit": False, "source": "yt"}


def rec(title="Never Gonna Give You Up", artist="Rick Astley", duration=213, plain=SONG_LYRICS, synced=None,
        instrumental=False):
    return {"id": 1, "trackName": title, "artistName": artist, "albumName": "", "duration": duration,
            "instrumental": instrumental, "plainLyrics": plain, "syncedLyrics": synced}


class _R:
    def __init__(self, status, body=None):
        self.status_code, self.body = status, body

    def json(self):
        return self.body


class Lrclib:
    """lyrics._session: /get answers the record with that exact title + artist (404 otherwise), /search by title.
    Counts calls and how many run at once; `gate` (an Event) holds every call until set."""

    def __init__(self, records=(), get_misses=False):
        self.records, self.get_misses = list(records), get_misses
        self.calls, self.error, self.status, self.gate, self.timeouts = [], None, None, None, []
        self.running = self.peak = 0
        self.lock = threading.Lock()

    def get(self, url, params=None, headers=None, timeout=None):
        path = url.split("/api", 1)[1]
        with self.lock:
            self.calls.append((path, dict(params or {})))
            self.timeouts.append(timeout)
            self.running += 1
            self.peak = max(self.peak, self.running)
        try:
            if self.gate is not None:
                self.gate.wait(10)
            if self.error:
                raise self.error
            if self.status:
                return _R(self.status, {})
            p = params or {}
            if path == "/get":
                hit = None if self.get_misses else next(
                    (r for r in self.records if r["trackName"] == p.get("track_name")
                     and r["artistName"] == p.get("artist_name")), None)
                return _R(200, hit) if hit else _R(404, {"code": 404, "name": "TrackNotFound"})
            return _R(200, [r for r in self.records if r["trackName"].lower() == str(p.get("track_name")).lower()])
        finally:
            with self.lock:
                self.running -= 1


class Src:
    def __init__(self, key, results=None):
        self.key, self.name, self.results, self.calls, self.error = key, key.upper(), results or {}, [], None

    def enabled(self):
        return True

    def search(self, q, limit):
        self.calls.append((q, limit))
        if self.error:
            raise self.error
        return [dict(r) for r in self.results.get(q, [])][:limit]


class Env:
    def __init__(self, monkeypatch, tmp_path):
        self.found = []          # what YouTube Music's song search answers
        self.ytm_calls = []
        self.ytm_error = None
        self.lrclib = Lrclib()
        self.yt, self.sp = Src("yt"), Src("sp")
        monkeypatch.setattr(sources, "SOURCES", {"yt": self.yt, "sp": self.sp})
        monkeypatch.setattr(ytmusic, "enabled", lambda: True)
        monkeypatch.setattr(ytmusic, "search", self._search)
        monkeypatch.setattr(lyrics, "_session", self.lrclib)
        monkeypatch.setattr(lyrics, "_RETRY_S", 0)
        monkeypatch.setattr(config, "LYRICS_FILE", tmp_path / "lyrics.json")
        monkeypatch.setattr(lyrics, "_cache", None)
        monkeypatch.setattr(lyrics, "_paused", {})
        monkeypatch.setattr(lyrics, "order", lambda: ["lrclib", "simpmusic", "youtube", "betterlyrics"])
        monkeypatch.setattr(LS._Slot, "active", 0)
        LS.clear()

    def _search(self, q, limit=20):
        self.ytm_calls.append((q, limit))
        if self.ytm_error:
            raise self.ytm_error
        return [dict(t) for t in self.found][:limit]

    def get(self, q, source="yt"):
        return app.app.test_client().get("/api/search/lyrics", query_string={"q": q, "source": source})


@pytest.fixture
def env(monkeypatch, tmp_path):
    e = Env(monkeypatch, tmp_path)
    yield e
    if e.lrclib.gate is not None:
        e.lrclib.gate.set()  # never leave the shared pool's threads waiting on a test's gate


# ---------- normalising ----------

def test_words_fold_unicode_case_punctuation_apostrophes_and_latin_accents():
    assert LS.words("Don’t  STOP—believin'!") == ["dont", "stop", "believin"]
    assert LS.words("ＬＯＶＥ ｍｅ　ｔｅｎｄｅｒ") == ["love", "me", "tender"]  # NFKC: full-width letters and space
    assert LS.words("Corazón, ÁNGEL; niño") == LS.words("corazon angel nino")
    assert LS.words("Straße") == ["strasse"]  # case folding, not just lowercasing
    assert LS.words("été") == LS.words("été") == ["ete"]  # decomposed = composed


def test_words_keep_marks_that_are_part_of_non_latin_words():
    hindi = "तुम ही हो"
    assert LS.words(hindi) == ["तुम", "ही", "हो"]  # vowel signs stay in their word
    assert LS.words("が") != LS.words("か")  # a dakuten is a different kana, not an accent
    assert LS.words("й") != LS.words("и")


def test_contains_needs_whole_contiguous_words():
    hay = LS.lyric_words(SONG_LYRICS)
    assert LS.contains(hay, "never gonna give")
    assert LS.contains(hay, "give you up never gonna let")  # over a line break
    assert not LS.contains(hay, "gonna give up")              # not contiguous
    assert not LS.contains(hay, "ever gonna give")            # part of a word is not a word
    assert not LS.contains(hay, "you up never gonna give")    # every word, in this order
    assert not LS.contains(hay, "")


def test_lyric_words_drop_lrc_stamps_word_tags_and_section_tags():
    text = "[ti:Song]\n[Chorus]\n[00:01.00]<00:01.00>Never <00:01.50>gonna give\n[00:03.00]you up"
    assert LS.lyric_words(text) == "never gonna give you up"


def test_phrase_needs_three_words_and_at_most_200_characters():
    assert LS.phrase_of("  Never,  gonna GIVE ") == "never gonna give"
    for q in ("", "two words", "!!! ... ???", "x " * 150):
        with pytest.raises(LS.SearchError) as e:
            LS.phrase_of(q)
        assert e.value.http_status == 400 and e.value.code == "invalid_query" and not e.value.retryable


# ---------- the route on YouTube ----------

def test_a_verified_song_comes_back_as_a_search_track(env):
    env.found = [ytm(V1), ytm(V2, title="Together Forever")]
    env.lrclib.records = [rec(), rec(title="Together Forever", plain="Together forever and never to part\nx\ny")]
    r = env.get("never gonna GIVE you up")
    assert r.status_code == 200
    body = r.get_json()
    assert isinstance(body, list) and [t["id"] for t in body] == [V1]
    t = body[0]
    assert (t["title"], t["channel"], t["source"], t["kept"], t["liked"]) == \
        ("Never Gonna Give You Up", "Rick Astley", "yt", False, False)
    assert set(ytm(V1)) <= set(t)  # every field /api/search gives a YouTube Music song
    assert env.ytm_calls == [("never gonna GIVE you up", LS.CANDIDATES)]


def test_lrclib_is_asked_by_the_candidates_signature_never_by_lyric_text(env):
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    env.lrclib.get_misses = True  # /get misses, the metadata /search finds it
    assert [t["id"] for t in env.get("gonna let you down").get_json()] == [V1]
    for path, params in env.lrclib.calls:
        assert "q" not in params
        assert params["track_name"] == "Never Gonna Give You Up" and params["artist_name"] == "Rick Astley"
    assert {p for p, _ in env.lrclib.calls} == {"/get", "/search"}
    assert all(t is not None and 0 < t <= lyrics._TIMEOUT for t in env.lrclib.timeouts)


def test_false_positives_stay_out(env):
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    for q in ("gonna give up", "ever gonna give you", "never gonna say goodbye", "up you give gonna"):
        LS.clear()
        assert env.get(q).get_json() == [], q


def test_a_record_of_another_song_or_artist_does_not_verify(env):
    env.found = [ytm(V1)]
    env.lrclib.get_misses = True
    env.lrclib.records = [rec(artist="Some Cover Band"), rec(title="Never Gonna Give You Up (Live)"),
                          rec(duration=300)]
    assert env.get("never gonna give you up").get_json() == []


def test_missing_and_instrumental_lyrics_leave_the_song_out(env):
    env.found = [ytm(V1), ytm(V2, title="Instrumental Song")]
    env.lrclib.records = [rec(title="Instrumental Song", plain=None, instrumental=True)]
    r = env.get("never gonna give you up")
    assert r.status_code == 200 and r.get_json() == []


def test_synced_only_lyrics_verify(env):
    env.found = [ytm(V1)]
    env.lrclib.records = [rec(plain=None, synced=SYNCED)]
    assert [t["id"] for t in env.get("give you up never gonna let").get_json()] == [V1]


def test_the_lyrics_cache_answers_first_and_is_not_written(env, tmp_path):
    entries = {V1: {"v": lyrics.VERSION, "provider": "youtube", "synced": None, "plain": SONG_LYRICS,
                    "instrumental": False, "at": time.time()},
               V2: {"v": lyrics.VERSION, "miss": True, "sig": "lrclib,simpmusic,youtube,betterlyrics",
                    "at": time.time()}}
    path = tmp_path / "lyrics.json"
    path.write_text(json.dumps(entries))
    before = path.read_text()
    env.found = [ytm(V1), ytm(V2)]
    env.lrclib.records = [rec()]
    assert [t["id"] for t in env.get("never gonna give").get_json()] == [V1]
    assert env.lrclib.calls == []  # a fresh hit and a fresh miss: nothing asked
    assert path.read_text() == before


def test_a_definitive_lrclib_answer_is_remembered_a_failure_is_not(env):
    env.found = [ytm(V1)]
    env.lrclib.error = lyrics.requests.ConnectionError("down")
    assert env.get("never gonna give").status_code == 503
    env.lrclib.error = None
    env.lrclib.records = [rec()]
    assert len(env.get("never gonna give").get_json()) == 1
    calls = len(env.lrclib.calls)
    assert len(env.get("gonna let you down").get_json()) == 1
    assert len(env.lrclib.calls) == calls  # the same song's lyrics, not fetched again


def test_duplicate_ids_are_listed_once(env):
    env.found = [ytm(V1), ytm(V1)]
    env.lrclib.records = [rec()]
    assert [t["id"] for t in env.get("never gonna give").get_json()] == [V1]


def test_blocked_artists_are_hidden_as_in_search(env, monkeypatch):
    import blocklist
    monkeypatch.setattr(blocklist, "matcher", lambda: blocklist.Matcher([{"id": None, "name": "Rick Astley"}]))
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    assert env.get("never gonna give").get_json() == []


# ---------- mapping onto the selected source ----------

def sp(native, title="Never Gonna Give You Up", artist="Rick Astley", duration=213):
    return {"id": f"sp:{native}", "title": title, "channel": artist, "artists": [{"name": artist}],
            "duration": duration, "source": "sp"}


QUERY = "Never Gonna Give You Up Rick Astley"


def test_a_verified_song_maps_to_the_selected_sources_own_id(env):
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    env.sp.results = {QUERY: [sp("other", title="Together Forever"), sp("4uLU6hMCjMI75M1A2tKUQC")]}
    body = env.get("never gonna give", "sp").get_json()
    assert [(t["id"], t["source"]) for t in body] == [("sp:4uLU6hMCjMI75M1A2tKUQC", "sp")]
    assert env.sp.calls == [(QUERY, LS.MAP_LIMIT)]


def test_an_unmatched_or_ambiguous_song_is_left_out_never_youtube(env):
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    env.sp.results = {QUERY: [sp("cover", artist="Someone Else"), sp("live", title="Never Gonna Give You Up (Live)")]}
    assert env.get("never gonna give", "sp").get_json() == []
    env.sp.results = {QUERY: [sp("a", duration=210), sp("b", duration=216)]}  # as close, 6 s apart: which one?
    assert env.get("never gonna give", "sp").get_json() == []
    env.sp.results = {QUERY: [sp("a", duration=207), sp("b")]}  # the exact length ranks clearly first
    assert [t["id"] for t in env.get("never gonna give", "sp").get_json()] == ["sp:b"]
    env.sp.results = {QUERY: [sp("a"), sp("b", duration=214)]}  # two ids alike: which one is the song can't be told
    assert env.get("never gonna give", "sp").get_json() == []
    env.sp.results = {QUERY: [sp("a"), sp("a")]}  # one id listed twice is one result
    assert [t["id"] for t in env.get("never gonna give", "sp").get_json()] == ["sp:a"]


LOVE = {"title": "Love", "artist": "Taylor Swift", "duration": 180, "album": ""}
LOVE_LYRICS = "I could love you in the morning light\nI could love you all through the night\nHold me close and hold me tight"


def test_lrclib_needs_the_very_same_title_and_artist():
    assert LS._same_song(LOVE, {"trackName": "Love", "artistName": "Taylor Swift", "duration": 181})
    assert not LS._same_song(LOVE, {"trackName": "Lover", "artistName": "Taylor Swift", "duration": 180})
    assert not LS._same_song(LOVE, {"trackName": "Love", "artistName": "Tailor Swift", "duration": 180})
    assert not LS._same_song(LOVE, {"trackName": "Love (Live)", "artistName": "Taylor Swift", "duration": 180})
    assert not LS._same_song(LOVE, {"trackName": "Love", "artistName": "Taylor Swift", "duration": 190})
    assert not LS._same_song({**LOVE, "artist": ""}, {"trackName": "Love", "artistName": "", "duration": 180})


def test_mapping_needs_the_very_same_title_and_artist_and_one_canonical_id():
    love = {"id": "mc:love", "title": "Love", "channel": "Taylor Swift", "duration": 180}
    assert LS.pick(LOVE, [{**love, "id": "mc:other", "title": "Lover"}], "mc") is None
    assert LS.pick(LOVE, [{**love, "channel": "Tailor Swift"}], "mc") is None
    assert LS.pick(LOVE, [{**love, "title": "Love (Live)"}], "mc") is None
    assert LS.pick(LOVE, [{**love, "id": "mc:other", "title": "Lover"}, love], "mc")["id"] == "mc:love"
    assert LS.pick(LOVE, [love, {**love, "id": "mc:second"}], "mc") is None  # same metadata and length, two ids
    assert LS.pick(LOVE, [love, dict(love)], "mc")["id"] == "mc:love"


def test_a_record_or_mapping_of_a_near_title_never_verifies_or_maps(env):
    env.found = [ytm(V1, title="Love", artist="Taylor Swift", duration=180)]
    env.lrclib.records = [rec(title="Lover", artist="Taylor Swift", duration=180, plain=LOVE_LYRICS)]
    assert env.get("could love you").get_json() == []
    LS.clear()
    env.lrclib.records = [rec(title="Love", artist="Taylor Swift", duration=180, plain=LOVE_LYRICS)]
    env.sp.results = {"Love Taylor Swift": [sp("lover", title="Lover", artist="Taylor Swift", duration=180)]}
    assert env.get("could love you", "sp").get_json() == []
    env.sp.results = {"Love Taylor Swift": [sp("love", title="Love", artist="Taylor Swift", duration=180)]}
    assert [t["id"] for t in env.get("could love you", "sp").get_json()] == ["sp:love"]


def test_results_not_of_the_selected_source_or_not_canonical_never_map(env):
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    env.sp.results = {QUERY: [{**sp("x"), "id": V2}, {**sp("x"), "id": "mc:123"}, {**sp("x"), "id": "sp:bad id"}]}
    assert env.get("never gonna give", "sp").get_json() == []


def test_two_candidates_mapping_to_one_id_are_listed_once(env):
    env.found = [ytm(V1), ytm(V2, title="Never Gonna Give You Up (Official Video)")]
    env.lrclib.records = [rec(), rec(title="Never Gonna Give You Up (Official Video)")]
    env.sp.results = {QUERY: [sp("one")]}
    assert [t["id"] for t in env.get("never gonna give", "sp").get_json()] == ["sp:one"]


def test_unverified_songs_are_never_searched_on_the_selected_source(env):
    env.found = [ytm(V1)]
    env.lrclib.records = []
    env.sp.results = {QUERY: [sp("one")]}
    assert env.get("never gonna give", "sp").get_json() == [] and env.sp.calls == []


def test_a_signed_sources_typed_failure_is_its_own_answer(env, monkeypatch):
    dz = Src("dz")
    dz.error = errors.ProviderFailure("dz", "connection_required", reason="not_connected")
    legacy.install(monkeypatch)
    monkeypatch.setitem(sources.SOURCES, "dz", dz)
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    r = env.get("never gonna give", "dz")
    body = r.get_json()
    assert r.status_code == 409 and body["provider"] == "dz" and body["code"] == "connection_required"
    assert body["retryable"] is False


def test_a_failing_selected_source_is_retryable(env):
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    env.sp.error = RuntimeError("catalog down")
    r = env.get("never gonna give", "sp")
    assert r.status_code == 503 and r.get_json()["retryable"] is True


# ---------- sources and switches ----------

def test_a_missing_source_is_the_default_source_as_in_search(env, monkeypatch):
    env.found = [ytm(V1)]
    env.lrclib.records = [rec()]
    env.sp.results = {QUERY: [sp("one")]}
    client = app.app.test_client()
    monkeypatch.setattr(sources, "default_key", lambda: "sp")
    for qs in ({"q": "never gonna give"}, {"q": "never gonna give", "source": ""},
               {"q": "never gonna give", "src": "yt"}):  # the ordinary route's parameter is not this one's
        r = client.get("/api/search/lyrics", query_string=qs)
        assert r.status_code == 200 and [(t["id"], t["source"]) for t in r.get_json()] == [("sp:one", "sp")], qs
    monkeypatch.setattr(sources, "default_key", lambda: "yt")
    r = client.get("/api/search/lyrics", query_string={"q": "never gonna give"})
    assert [(t["id"], t["source"]) for t in r.get_json()] == [(V1, "yt")]
    assert LS.search("never gonna give")[0]["id"] == V1


def test_an_unknown_or_disabled_source_is_a_400(env, monkeypatch):
    for key in ("zz", "mc", "nd"):  # a retired provider and the library aren't search sources
        r = env.get("never gonna give", key)
        assert r.status_code == 400 and r.get_json() == {"error": "unknown source", "code": "unknown_source",
                                                         "reason": "", "retryable": False}, key
    monkeypatch.setattr(env.sp, "enabled", lambda: False)  # registered, then switched off
    r = env.get("never gonna give", "sp")
    assert r.status_code == 400 and r.get_json()["code"] == "source_disabled" and not r.get_json()["retryable"]
    assert env.ytm_calls == []


def test_a_short_query_is_a_400_without_any_lookup(env):
    r = env.get("two words")
    assert r.status_code == 400 and r.get_json()["code"] == "invalid_query"
    assert env.ytm_calls == [] and env.lrclib.calls == []


def test_youtube_music_off_is_a_typed_non_retryable_503_lrclib_off_or_paused_a_retryable_one(env, monkeypatch):
    monkeypatch.setattr(ytmusic, "enabled", lambda: False)
    r = env.get("never gonna give", "sp")
    assert r.status_code == 503 and r.get_json() == {
        "error": "Lyrics search needs YouTube Music (REEF_YTMUSIC=0)", "code": "discovery_unavailable",
        "reason": "ytmusic_off", "retryable": False}
    monkeypatch.setattr(ytmusic, "enabled", lambda: True)
    monkeypatch.setattr(lyrics, "order", lambda: ["simpmusic"])
    r = env.get("never gonna give")
    assert r.status_code == 503 and r.headers["Retry-After"] == str(LS.RETRY_AFTER) and r.get_json() == {
        "error": "Lyrics search needs LRCLIB among the lyrics sources", "code": "lyrics_unavailable",
        "reason": "lrclib_off", "retryable": True}
    monkeypatch.setattr(lyrics, "order", lambda: ["lrclib", "simpmusic"])
    monkeypatch.setitem(lyrics._paused, "lrclib", time.time() + 600)
    assert not lyrics.lrclib_ready()
    r = env.get("never gonna give")
    assert r.status_code == 503 and r.headers["Retry-After"] == str(LS.RETRY_AFTER)
    assert r.get_json()["code"] == "lyrics_search_unavailable" and r.get_json()["reason"] == "lrclib_paused"
    assert r.get_json()["retryable"] is True
    assert env.ytm_calls == [] and env.lrclib.calls == []


def test_no_match_is_an_empty_array(env):
    env.found = []
    r = env.get("words nobody ever sang")
    assert r.status_code == 200 and r.get_json() == []


# ---------- failures ----------

def test_discovery_failure_is_retryable(env):
    env.ytm_error = RuntimeError("HTTP 429: Too Many Requests")
    r = env.get("never gonna give")
    assert r.status_code == 503 and r.headers["Retry-After"] == str(LS.RETRY_AFTER)
    assert r.headers["Cache-Control"] == "no-store"
    assert r.get_json() == {"error": "YouTube Music search failed, try again", "code": "discovery_unavailable",
                            "reason": "rate_limited", "retryable": True}


def test_lrclib_trouble_with_nothing_verified_is_retryable_and_partial_results_still_answer(env):
    env.found = [ytm(V1)]
    env.lrclib.error = lyrics.requests.ConnectionError("down")
    r = env.get("never gonna give")
    assert r.status_code == 503 and r.get_json()["code"] == "lyrics_search_unavailable"
    assert r.get_json()["reason"] == "network" and r.get_json()["retryable"] is True

    env.lrclib.error = None
    entries = {V1: {"v": lyrics.VERSION, "provider": "lrclib", "synced": None, "plain": SONG_LYRICS,
                    "instrumental": False, "at": time.time()}}
    config.LYRICS_FILE.write_text(json.dumps(entries))
    lyrics._cache = None
    env.found = [ytm(V1), ytm(V2, title="Other Song")]
    env.lrclib.status = 503
    r = env.get("never gonna give")
    assert r.status_code == 200 and [t["id"] for t in r.get_json()] == [V1]


def test_lrclib_rate_limit_pauses_it_for_the_chain_too(env):
    env.found = [ytm(V1), ytm(V2, title="Other Song")]
    env.lrclib.status = 429
    r = env.get("never gonna give")
    assert r.status_code == 503 and r.get_json()["reason"] == "rate_limited"
    assert not lyrics.lrclib_ready() and "lrclib" in lyrics._paused
    assert len(env.lrclib.calls) == 1  # the second candidate saw the pause and didn't ask


# ---------- time and concurrency ----------

def test_at_most_two_verifications_run_at_once(env, monkeypatch):
    env.found = [ytm(v, title=f"Song {v}") for v in (V1, V2, V3, V4, V5)]
    env.lrclib.records = [rec(title=f"Song {v}") for v in (V1, V2, V3, V4, V5)]
    gate = env.lrclib.gate = threading.Event()
    threading.Timer(0.3, gate.set).start()
    assert len(env.get("never gonna give").get_json()) == 5
    assert env.lrclib.peak == LS.WORKERS == 2


def test_the_answer_comes_within_the_budget_and_nothing_starts_after_it(env, monkeypatch):
    monkeypatch.setattr(LS, "BUDGET_S", 0.6)
    monkeypatch.setattr(LS, "MARGIN_S", 0.1)
    env.found = [ytm(v, title=f"Song {v}") for v in (V1, V2, V3, V4, V5)]
    gate = env.lrclib.gate = threading.Event()
    t0 = time.monotonic()
    r = env.get("never gonna give")
    took = time.monotonic() - t0
    assert r.status_code == 503 and r.get_json()["reason"] == "deadline" and r.get_json()["retryable"] is True
    assert took < LS.BUDGET_S + 0.3
    assert len(env.lrclib.calls) == LS.WORKERS  # the others were cancelled before they started
    assert all(t <= LS.BUDGET_S for t in env.lrclib.timeouts)  # each request's timeout is what was left
    assert LS._Slot.active == 1  # the running jobs still hold the slot after the answer
    gate.set()
    for _ in range(100):
        if LS._Slot.active == 0:
            break
        time.sleep(0.02)
    assert LS._Slot.active == 0
    assert len(env.lrclib.calls) <= LS.WORKERS * 2  # a cut job makes no further request after the deadline


def test_slow_discovery_is_cut_and_holds_its_slot_until_it_ends(env, monkeypatch):
    monkeypatch.setattr(LS, "BUDGET_S", 0.4)
    monkeypatch.setattr(LS, "MARGIN_S", 0.1)
    gate = threading.Event()

    def slow(q, limit=20):
        gate.wait(10)
        return [ytm(V1)]
    monkeypatch.setattr(ytmusic, "search", slow)
    t0 = time.monotonic()
    r = env.get("never gonna give")
    assert r.status_code == 503 and r.get_json()["reason"] == "deadline"
    assert time.monotonic() - t0 < LS.BUDGET_S + 0.3
    assert LS._Slot.active == 1
    gate.set()
    for _ in range(100):
        if LS._Slot.active == 0:
            break
        time.sleep(0.02)
    assert LS._Slot.active == 0 and env.lrclib.calls == []  # its candidates were never verified


def test_discovery_answering_at_the_deadline_is_a_retryable_503_not_an_empty_answer(env, monkeypatch):
    monkeypatch.setattr(LS, "BUDGET_S", 0.3)
    monkeypatch.setattr(LS, "MARGIN_S", 0.1)
    for found in ([], [ytm(V1)]):
        def late(q, slot, deadline, found=found):
            time.sleep(0.25)  # discovery's answer arrives once the deadline has passed
            return [dict(t) for t in found]
        monkeypatch.setattr(LS, "_discovered", late)
        env.lrclib.records = [rec()]
        r = env.get("never gonna give")
        assert r.status_code == 503 and r.get_json()["reason"] == "deadline" and r.get_json()["retryable"] is True
        assert env.lrclib.calls == []  # nothing was scheduled after the deadline
    assert LS._Slot.active == 0


def test_nothing_is_submitted_once_the_deadline_has_passed(env, monkeypatch):
    monkeypatch.setattr(LS, "BUDGET_S", 0.4)
    monkeypatch.setattr(LS, "MARGIN_S", 0.1)
    env.found = [ytm(v, title=f"Song {v}") for v in (V1, V2, V3, V4, V5)]
    real, submitted = LS._pool, []

    class LatePool:
        def submit(self, *args):
            submitted.append(args[1]["id"])
            future = real.submit(*args)
            time.sleep(0.35)  # the deadline passes while the first job is being submitted
            return future
    monkeypatch.setattr(LS, "_pool", LatePool())
    r = env.get("never gonna give")
    assert r.status_code == 503 and r.get_json()["reason"] == "deadline"
    assert submitted == [V1]
    for _ in range(100):
        if LS._Slot.active == 0:
            break
        time.sleep(0.02)
    assert LS._Slot.active == 0


def test_searches_beyond_the_slots_are_busy(env, monkeypatch):
    monkeypatch.setattr(LS._Slot, "active", LS.SLOTS)
    r = env.get("never gonna give")
    assert r.status_code == 503 and r.get_json()["reason"] == "busy" and r.get_json()["retryable"] is True
    assert env.ytm_calls == [] and LS._Slot.active == LS.SLOTS


def test_get_within_never_asks_without_time_left(env):
    with pytest.raises(TimeoutError):
        lyrics.get_within("/get", {"track_name": "x", "artist_name": "y"}, time.monotonic())
    assert env.lrclib.calls == []


# ---------- the ordinary routes ----------

def test_the_ordinary_search_route_is_unchanged(env, monkeypatch):
    monkeypatch.setattr(app, "_prefetch_listed", lambda ids: None)
    env.yt.results = {"never gonna give": [ytm(V1)]}
    body = app.app.test_client().get("/api/search?q=never+gonna+give&src=yt").get_json()
    assert [t["id"] for t in body] == [V1]
    assert env.lrclib.calls == [] and env.ytm_calls == []
