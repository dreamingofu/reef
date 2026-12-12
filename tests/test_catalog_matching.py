"""sources/catalog_matching.py: a catalog-only track (Spotify, Apple Music, ...) plays through the same song on
YouTube / Monochrome, offline with fake sources."""
import inspect
import threading

import pytest

import config
import matching
import sources
from sources import catalog_matching as cm
from sources.base import Source

SONG = {"title": "Never Gonna Give You Up", "artist": "Rick Astley", "album": "Whenever You Need Somebody",
        "duration": 214, "art": None, "isrc": "GBARL9300135"}
GOOD = {"id": "dQw4w9WgXcQ", "title": "Never Gonna Give You Up", "channel": "Rick Astley",
        "artists": [{"name": "Rick Astley"}], "duration": 213, "source": "yt"}
COVER = {"id": "aaaaaaaaaaa", "title": "Never Gonna Give You Up", "channel": "Some Cover Band", "duration": 214,
         "source": "yt"}
LIVE = {"id": "bbbbbbbbbbb", "title": "Never Gonna Give You Up (Live)", "channel": "Rick Astley", "duration": 214,
        "source": "yt"}
PREVIEW = {"id": "ccccccccccc", "title": "Never Gonna Give You Up", "channel": "Rick Astley", "duration": 30,
           "source": "yt"}
VIDEO = {"id": "ddddddddddd", "title": "Rick Astley - Never Gonna Give You Up (Official Music Video)",
         "channel": "Rick Astley", "duration": 212, "source": "yt"}
MC_GOOD = {"id": "mc:12345", "title": "Never Gonna Give You Up", "channel": "Rick Astley", "duration": 214,
           "source": "mc"}


class Catalog(Source):
    key = "sp"
    name = "Spotify"
    catalog_only = True

    def __init__(self, info=SONG):
        self._info, self.asked = info, []

    def info(self, native_id, hint=None):
        self.asked.append(native_id)
        if isinstance(self._info, Exception):
            raise self._info
        return dict(self._info)


class Audio(Source):
    def __init__(self, key, results=(), on=True, error=None, entry=None):
        self.key, self.name = key, {"yt": "YouTube", "mc": "Monochrome"}[key]
        self.results, self.on, self.error, self.entry = list(results), on, error, entry
        self.searches, self.resolved, self.calls = [], [], []

    def enabled(self):
        return self.on

    def search(self, q, limit=10):
        assert not cm._lock.locked(), "no lock may be held over a search"
        self.searches.append((q, limit))
        if self.error:
            raise self.error
        return [dict(t) for t in self.results]

    def resolve(self, native_id, turn=None):
        assert not cm._lock.locked(), "no lock may be held over a resolve"
        self.resolved.append((native_id, turn))
        if self.entry is not None:
            return self.entry
        return {"url": f"https://audio.example/{self.key}/{native_id}", "headers": {}, "mime": None, "ext": "m4a"}

    def usable(self, native_id, entry):
        self.calls.append(("usable", native_id))
        return False

    def failed(self, native_id, entry, verdict):
        self.calls.append(("failed", native_id, verdict))

    def forget(self, native_id):
        self.calls.append(("forget", native_id))


@pytest.fixture(autouse=True)
def _isolated(monkeypatch, tmp_path):
    monkeypatch.setattr(config, "MATCHES_FILE", tmp_path / "matches.json")
    monkeypatch.setattr(config, "BLOCKLIST_FILE", tmp_path / "blocklist.json")
    cm.clear()
    yield
    cm.clear()


def register(monkeypatch, *audio):
    keys = {a.key for a in audio}
    for key in ("yt", "mc"):
        if key not in keys:
            monkeypatch.delitem(sources.SOURCES, key, raising=False)
    for a in audio:
        monkeypatch.setitem(sources.SOURCES, a.key, a)


def test_signature_is_the_contract_the_korean_sources_import():
    assert list(inspect.signature(cm.resolve_catalog).parameters) == ["source", "native_id", "turn"]
    assert inspect.signature(cm.resolve_catalog).parameters["turn"].default is None


def test_good_candidate_resolves_on_its_own_source_with_turn_and_origin(monkeypatch):
    yt = Audio("yt", [COVER, GOOD])
    register(monkeypatch, yt)
    turn = object()
    entry = cm.resolve_catalog(Catalog(), "4PTG3Z6ehGkBFwjybzWkR8", turn)
    assert entry["url"] == "https://audio.example/yt/dQw4w9WgXcQ"
    assert yt.resolved == [("dQw4w9WgXcQ", turn)]
    assert entry["matched"]["id"] == "dQw4w9WgXcQ" and entry["matched"]["source"] == "yt"
    assert entry["matched"]["origin"] == "sp:4PTG3Z6ehGkBFwjybzWkR8"
    assert entry["matched"]["score"] >= cm.ACCEPT
    assert yt.searches[0] == ("Never Gonna Give You Up Rick Astley", cm.CANDIDATES)


@pytest.mark.parametrize("wrong", [COVER, LIVE, PREVIEW], ids=["other-artist", "live-version", "30s-preview"])
def test_rejects_unrelated_artists_versions_and_previews(monkeypatch, wrong):
    yt = Audio("yt", [wrong])
    register(monkeypatch, yt)
    with pytest.raises(cm.NoMatch):
        cm.resolve_catalog(Catalog(), "4PTG3Z6ehGkBFwjybzWkR8")
    assert yt.resolved == []
    assert len(yt.searches) <= cm.MAX_QUERIES


def test_live_catalog_song_takes_the_live_upload_not_the_studio_one(monkeypatch):
    yt = Audio("yt", [GOOD, LIVE])
    register(monkeypatch, yt)
    entry = cm.resolve_catalog(Catalog({**SONG, "title": "Never Gonna Give You Up - Live"}), "x" * 22)
    assert entry["matched"]["id"] == LIVE["id"]


def test_a_music_video_upload_is_the_same_song(monkeypatch):
    register(monkeypatch, Audio("yt", [VIDEO]))
    assert cm.resolve_catalog(Catalog(), "x" * 22)["matched"]["id"] == VIDEO["id"]


def test_acceptable_needs_known_alike_artist():
    assert cm.acceptable(SONG, GOOD)
    assert not cm.acceptable(SONG, {**GOOD, "channel": "", "artists": None})
    assert not cm.acceptable({**SONG, "artist": ""}, GOOD)
    assert cm.acceptable({**SONG, "duration": None}, PREVIEW)  # unknown length: title + artist decide


def test_at_most_two_queries_and_bounded_candidates(monkeypatch):
    yt = Audio("yt", [COVER] * 40)
    register(monkeypatch, yt)
    with pytest.raises(cm.NoMatch):
        cm.resolve_catalog(Catalog(), "x" * 22)
    assert len(yt.searches) == cm.MAX_QUERIES
    assert all(limit == cm.CANDIDATES for _, limit in yt.searches)


def test_title_only_second_query_with_one_source(monkeypatch):
    yt = Audio("yt", [])
    register(monkeypatch, yt)
    with pytest.raises(cm.NoMatch):
        cm.resolve_catalog(Catalog(), "x" * 22)
    assert [q for q, _ in yt.searches] == ["Never Gonna Give You Up Rick Astley", "Never Gonna Give You Up"]


@pytest.mark.parametrize("key, name", [("sp", "Spotify"), ("ap", "Apple Music")])
def test_catalog_songs_match_on_youtube_only(monkeypatch, key, name):
    """A retired provider is never asked, even registered and holding the very song YouTube doesn't have."""
    yt, mc = Audio("yt", [COVER]), Audio("mc", [MC_GOOD])
    register(monkeypatch, yt, mc)
    cat = Catalog()
    cat.key, cat.name = key, name
    with pytest.raises(cm.NoMatch):
        cm.resolve_catalog(cat, "x" * 22)
    yt.results = [GOOD]
    matched = cm.resolve_catalog(cat, "x" * 22)["matched"]
    assert (matched["id"], matched["source"], matched["origin"]) == (GOOD["id"], "yt", f"{key}:" + "x" * 22)
    assert mc.searches == [] and mc.resolved == [] and cm.AUDIO_KEYS == ("yt",)


def test_disabled_youtube_is_never_searched_or_resolved(monkeypatch):
    yt, mc = Audio("yt", [GOOD], on=False), Audio("mc", [MC_GOOD])
    register(monkeypatch, yt, mc)
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog(), "x" * 22)
    assert yt.searches == [] and yt.resolved == [] and mc.searches == []


def test_no_audio_source_on_is_source_unavailable(monkeypatch):
    register(monkeypatch, Audio("yt", [GOOD], on=False))
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog(), "x" * 22)


def test_never_resolves_through_another_catalog_source(monkeypatch):
    fake = Audio("yt", [GOOD])
    fake.catalog_only = True
    register(monkeypatch, fake)
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog(), "x" * 22)
    with pytest.raises(cm.CatalogError):
        cm.resolve_catalog(Audio("yt"), "dQw4w9WgXcQ")


def test_unknown_song_or_failed_lookup_is_source_unavailable(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog({}), "x" * 22)
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog(RuntimeError("boom")), "x" * 22)
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog({**SONG, "artist": ""}), "x" * 22)  # a title alone is not enough
    assert yt.searches == []


def test_every_search_failing_is_source_unavailable_not_no_match(monkeypatch):
    register(monkeypatch, Audio("yt", error=RuntimeError("down")), Audio("mc", error=RuntimeError("down")))
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog(), "x" * 22)


def test_entry_without_a_stream_url_is_refused(monkeypatch):
    register(monkeypatch, Audio("yt", [GOOD], entry={"url": None}))
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog(), "x" * 22)
    assert cm._cache == {}


def test_cached_match_skips_the_search_and_stays_per_catalog_identity(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    sp = Catalog()
    cm.resolve_catalog(sp, "x" * 22)
    cm.resolve_catalog(sp, "x" * 22)
    assert len(yt.searches) == 1 and len(yt.resolved) == 2
    ap = Catalog()
    ap.key, ap.name = "ap", "Apple Music"
    cm.resolve_catalog(ap, "x" * 22)  # same native id, other catalog: its own match
    assert len(yt.searches) == 2


def test_cached_match_is_not_played_while_youtube_is_off(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    assert cm.resolve_catalog(Catalog(), "x" * 22)["matched"]["source"] == "yt"
    yt.on = False
    with pytest.raises(cm.SourceUnavailable):
        cm.resolve_catalog(Catalog(), "x" * 22)
    assert len(yt.resolved) == 1


def test_cached_match_expires(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    cm.resolve_catalog(Catalog(), "x" * 22)
    with cm._lock:
        next(iter(cm._cache.values()))["at"] -= cm.CACHE_TTL + 1
    cm.resolve_catalog(Catalog(), "x" * 22)
    assert len(yt.searches) == 2


def test_cache_is_bounded(monkeypatch):
    monkeypatch.setattr(cm, "CACHE_MAX", 3)
    register(monkeypatch, Audio("yt", [GOOD]))
    for i in range(5):
        cm.resolve_catalog(Catalog(), f"{i}" * 22)
    assert len(cm._cache) == 3


def test_failed_resolve_drops_the_match(monkeypatch):
    class Dead(Audio):
        def resolve(self, native_id, turn=None):
            raise RuntimeError("This video is unavailable")
    register(monkeypatch, Dead("yt", [GOOD]))
    with pytest.raises(RuntimeError):
        cm.resolve_catalog(Catalog(), "x" * 22)
    assert cm._cache == {}


def test_manual_fix_for_the_catalog_id_wins(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    matching.remember("sp:" + "x" * 22, {"id": "eeeeeeeeeee", "title": "x"}, manual=True)
    entry = cm.resolve_catalog(Catalog(), "x" * 22)
    assert entry["matched"]["id"] == "eeeeeeeeeee" and yt.searches == []


def test_automatic_or_shared_title_keys_are_not_manual_fixes(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    matching.remember("sp:" + "x" * 22, {"id": "eeeeeeeeeee", "title": "x"})  # automatic: not a fix
    matching.remember(matching.key_for(SONG["title"], SONG["artist"]), {"id": "fffffffffff", "title": "x"},
                      manual=True)  # "Song (Live)" shares this key: never used for a catalog id
    assert cm.resolve_catalog(Catalog(), "x" * 22)["matched"]["id"] == GOOD["id"]


def test_manual_fix_to_a_retired_provider_falls_back_to_matching_and_stays_stored(monkeypatch):
    yt, mc = Audio("yt", [GOOD]), Audio("mc", [MC_GOOD])
    register(monkeypatch, yt, mc)
    matching.remember("sp:" + "x" * 22, {"id": "mc:12345", "title": "x"}, manual=True)
    assert cm.resolve_catalog(Catalog(), "x" * 22)["matched"]["id"] == GOOD["id"]
    assert mc.resolved == [] and matching.cached("sp:" + "x" * 22)["id"] == "mc:12345"


def test_blocked_artist_never_matches(monkeypatch):
    import blocklist
    register(monkeypatch, Audio("yt", [GOOD]))
    monkeypatch.setattr(blocklist, "filter_tracks", lambda tracks: [])
    with pytest.raises(cm.NoMatch):
        cm.resolve_catalog(Catalog(), "x" * 22)


def test_concurrent_resolves_of_one_track_both_play(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    out, errors = [], []

    def run():
        try:
            out.append(cm.resolve_catalog(Catalog(), "x" * 22)["matched"]["id"])
        except Exception as e:  # pragma: no cover - reported below
            errors.append(e)
    threads = [threading.Thread(target=run) for _ in range(8)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert errors == [] and out == [GOOD["id"]] * 8 and len(cm._cache) == 1


def test_streamer_hooks_go_to_the_matched_source(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    sp = Catalog()
    assert cm.usable(sp, "x" * 22, {}) is False  # an entry that names no match is never trusted
    cm.failed(sp, "x" * 22, {}, "denied")
    assert yt.calls == []
    entry = cm.resolve_catalog(sp, "x" * 22)
    assert cm.usable(sp, "x" * 22, entry) is False
    cm.failed(sp, "x" * 22, entry, "denied")
    cm.forget(sp, "x" * 22)
    assert yt.calls == [("usable", GOOD["id"]), ("failed", GOOD["id"], "denied"), ("forget", GOOD["id"])]


def test_hooks_trust_only_the_entry_s_own_match_and_its_source_s_answer(monkeypatch):
    yt = Audio("yt", [GOOD])
    yt.usable = lambda native_id, entry: yt.calls.append(("usable", native_id)) or True
    register(monkeypatch, yt)
    entry = cm.resolve_catalog(Catalog(), "x" * 22)
    assert cm.usable(Catalog(), "x" * 22, entry) is True
    assert cm.usable(Catalog(), "x" * 22, {k: v for k, v in entry.items() if k != "matched"}) is False
    assert cm.usable(Catalog(), "x" * 22, {**entry, "matched": {k: entry["matched"][k]
                                                                for k in ("id", "source", "origin")}}) is True
    assert yt.calls == [("usable", GOOD["id"])] * 2


def test_manual_fix_without_a_recent_match_reaches_its_source(monkeypatch):
    # the root probe: a manual pick on an empty recent cache used to say usable and tell no source anything
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    matching.remember("sp:" + "x" * 22, {"id": "eeeeeeeeeee", "title": "x"}, manual=True)
    sp = Catalog()
    entry = cm.resolve_catalog(sp, "x" * 22)
    assert entry["matched"]["id"] == "eeeeeeeeeee" and cm._cache == {}
    assert cm.usable(sp, "x" * 22, entry) is False
    cm.failed(sp, "x" * 22, entry, "denied")
    cm.forget(sp, "x" * 22)
    assert yt.calls == [("usable", "eeeeeeeeeee"), ("failed", "eeeeeeeeeee", "denied"), ("forget", "eeeeeeeeeee")]


def test_manual_fix_after_an_automatic_match_takes_the_hooks_and_late_old_failures_stay_old(monkeypatch):
    yt = Audio("yt", [GOOD])
    yt.usable = lambda native_id, entry: yt.calls.append(("usable", native_id)) or True
    register(monkeypatch, yt)
    sp = Catalog()
    old = cm.resolve_catalog(sp, "x" * 22)
    assert old["matched"]["id"] == GOOD["id"]
    matching.remember("sp:" + "x" * 22, {"id": "eeeeeeeeeee", "title": "x"}, manual=True)
    assert cm.usable(sp, "x" * 22, old) is False  # the fix wins over the entry that was playing, unasked
    new = cm.resolve_catalog(sp, "x" * 22)
    assert new["matched"]["id"] == "eeeeeeeeeee"
    cached = dict(cm._cache[("sp", "x" * 22)])
    assert cm.usable(sp, "x" * 22, new) is True
    cm.failed(sp, "x" * 22, new, "token")
    cm.failed(sp, "x" * 22, old, "denied")  # a late failure of the older entry: its own match, not the fix
    cm.forget(sp, "x" * 22)                 # the next resolve plays the fix: that's what is forgotten
    assert yt.calls == [("usable", "eeeeeeeeeee"), ("failed", "eeeeeeeeeee", "token"),
                        ("failed", GOOD["id"], "denied"), ("forget", "eeeeeeeeeee")]
    assert cm._cache[("sp", "x" * 22)] == cached  # neither the fix nor the old entry's failure touched it
    assert cm.resolve_catalog(sp, "x" * 22)["matched"]["id"] == "eeeeeeeeeee"


def test_entry_of_the_manual_fix_itself_or_a_fix_on_a_source_turned_off_stays_usable(monkeypatch):
    yt, mc = Audio("yt", [GOOD]), Audio("mc", [MC_GOOD])
    yt.usable = lambda native_id, entry: yt.calls.append(("usable", native_id)) or True
    register(monkeypatch, yt, mc)
    sp = Catalog()
    entry = cm.resolve_catalog(sp, "x" * 22)
    matching.remember("sp:" + "x" * 22, {"id": GOOD["id"], "title": "x"}, manual=True)  # the fix is this song
    assert cm.usable(sp, "x" * 22, entry) is True
    matching.remember("sp:" + "x" * 22, {"id": "mc:999", "title": "x"}, manual=True)
    # a fix that names a retired provider is not used: the entry plays as before
    assert cm.usable(sp, "x" * 22, entry) is True
    matching.remember("sp:" + "x" * 22, {"id": "not an id", "title": "x"}, manual=True)
    assert cm.usable(sp, "x" * 22, entry) is True
    assert yt.calls == [("usable", GOOD["id"])] * 3 and mc.calls == []


def test_late_failure_of_an_older_match_never_reaches_the_newer_one(monkeypatch):
    yt = Audio("yt", [GOOD])
    register(monkeypatch, yt)
    sp = Catalog()
    old = cm.resolve_catalog(sp, "x" * 22)
    with cm._lock:
        cm._cache[("sp", "x" * 22)]["at"] -= cm.CACHE_TTL + 1
    yt.results = [VIDEO]
    new = cm.resolve_catalog(sp, "x" * 22)
    assert (old["matched"]["id"], new["matched"]["id"]) == (GOOD["id"], VIDEO["id"])
    cm.failed(sp, "x" * 22, old, "missing")
    cm.forget(sp, "x" * 22)
    assert yt.calls == [("failed", GOOD["id"], "missing"), ("forget", VIDEO["id"])]
    assert cm._cache[("sp", "x" * 22)]["id"] == VIDEO["id"]


def test_hooks_of_a_source_turned_off_tell_no_one(monkeypatch):
    yt, mc = Audio("yt", [GOOD]), Audio("mc", [])
    register(monkeypatch, yt, mc)
    sp = Catalog()
    entry = cm.resolve_catalog(sp, "x" * 22)
    yt.on = False
    assert cm.usable(sp, "x" * 22, entry) is False
    cm.failed(sp, "x" * 22, entry, "denied")
    cm.forget(sp, "x" * 22)
    assert yt.calls == [] and mc.calls == []


@pytest.mark.parametrize("matched", [
    None, "dQw4w9WgXcQ", [], {},
    {"id": GOOD["id"], "source": "yt"},                                         # no origin
    {"id": GOOD["id"], "source": "yt", "origin": "sp:" + "y" * 22},             # another catalog track
    {"id": GOOD["id"], "source": "yt", "origin": "ap:" + "x" * 22},             # another catalog, same native id
    {"id": GOOD["id"], "source": "mc", "origin": "sp:" + "x" * 22},             # an id of yt said to be mc's
    {"id": "mc:12345", "source": "yt", "origin": "sp:" + "x" * 22},
    {"id": "sp:" + "x" * 22, "source": "sp", "origin": "sp:" + "x" * 22},       # a catalog id
    {"id": "nd:abc", "source": "nd", "origin": "sp:" + "x" * 22},               # not an audio source here
    {"id": "yt:" + GOOD["id"], "source": "yt", "origin": "sp:" + "x" * 22},     # not canonical
    {"id": "dQw4w9WgXc", "source": "yt", "origin": "sp:" + "x" * 22},           # malformed
    {"id": ["dQw4w9WgXcQ"], "source": "yt", "origin": "sp:" + "x" * 22},
    {"id": GOOD["id"], "source": "yt", "origin": None},
], ids=lambda m: repr(m)[:40])
def test_malformed_or_foreign_match_identity_is_never_a_hook_target(monkeypatch, matched):
    yt, mc = Audio("yt", [GOOD]), Audio("mc", [MC_GOOD])
    register(monkeypatch, yt, mc)
    sp = Catalog()
    cm.resolve_catalog(sp, "x" * 22)  # a recent match that a bad entry must not borrow
    entry = {"url": "https://audio.example/x", "matched": matched}
    assert cm.usable(sp, "x" * 22, entry) is False
    cm.failed(sp, "x" * 22, entry, "denied")
    assert cm.usable(sp, "x" * 22, None) is False
    assert yt.calls == [] and mc.calls == []


def test_entry_of_a_catalog_only_source_on_an_audio_key_is_never_a_hook_target(monkeypatch):
    fake = Audio("yt", [GOOD])
    fake.catalog_only = True
    register(monkeypatch, fake)
    entry = {"url": "https://audio.example/x", "matched": {"id": GOOD["id"], "source": "yt",
                                                           "origin": "sp:" + "x" * 22}}
    assert cm.usable(Catalog(), "x" * 22, entry) is False
    cm.failed(Catalog(), "x" * 22, entry, "denied")
    assert fake.calls == []


def test_late_failed_resolve_never_drops_a_newer_remembering_of_the_same_match(monkeypatch):
    gate, entered = threading.Event(), threading.Event()

    class Slow(Audio):
        def resolve(self, native_id, turn=None):
            if threading.current_thread().name == "late":
                entered.set()
                gate.wait(5)
                raise RuntimeError("This video is unavailable")
            return super().resolve(native_id, turn)
    yt = Slow("yt", [GOOD])
    register(monkeypatch, yt)
    sp = Catalog()
    cm.resolve_catalog(sp, "x" * 22)
    errors = []
    late = threading.Thread(name="late", target=lambda: errors.append(
        pytest.raises(RuntimeError, cm.resolve_catalog, sp, "x" * 22)))
    late.start()
    assert entered.wait(5)
    with cm._lock:  # meanwhile the match ages out and the same upload is matched again
        cm._cache[("sp", "x" * 22)]["at"] -= cm.CACHE_TTL + 1
    cm.resolve_catalog(sp, "x" * 22)
    newer = dict(cm._cache[("sp", "x" * 22)])
    gate.set()
    late.join(5)
    assert errors and cm._cache.get(("sp", "x" * 22)) == newer


@pytest.mark.parametrize("fence", ["forget", "clear"])
def test_search_running_across_forget_or_clear_never_publishes_its_match(monkeypatch, fence):
    gate, entered = threading.Event(), threading.Event()

    class Slow(Audio):
        def search(self, q, limit=10):
            entered.set()
            gate.wait(5)
            return super().search(q, limit)
    yt = Slow("yt", [GOOD])
    register(monkeypatch, yt)
    sp = Catalog()
    out = []
    t = threading.Thread(target=lambda: out.append(cm.resolve_catalog(sp, "x" * 22)))
    t.start()
    assert entered.wait(5)
    cm.forget(sp, "x" * 22) if fence == "forget" else cm.clear()
    gate.set()
    t.join(5)
    assert out[0]["matched"]["id"] == GOOD["id"]  # the stream still plays
    assert cm._cache == {} and yt.calls == []      # but the match wasn't kept past the forget / clear
    cm.resolve_catalog(sp, "x" * 22)               # a search started after it keeps its match
    assert cm._cache[("sp", "x" * 22)]["id"] == GOOD["id"]


def test_fences_are_bounded_and_an_evicted_one_still_fences(monkeypatch):
    monkeypatch.setattr(cm, "CACHE_MAX", 2)
    register(monkeypatch, Audio("yt", [GOOD]))
    started = cm._start()
    for i in range(3):
        cm.forget(Catalog(), f"{i}" * 22)
    assert len(cm._fences) == 2
    cm._remember("sp", "0" * 22, {"key": "yt", "native": GOOD["id"], "id": GOOD["id"], "score": 1}, 0, started)
    assert cm._cache == {}
