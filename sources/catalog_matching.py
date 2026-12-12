"""Playing a catalog-only track through the same song on an existing audio source.

Catalog sources (Spotify, Apple Music, Bugs, Melon, Genie) know songs, not audio Reef may stream. Their `resolve`
calls `resolve_catalog(source, native_id, turn)`, which:

- reads the song's own tags from `source.info` (title, artist, duration, album); without a title and an artist
  there is nothing safe to match, so it fails instead of guessing;
- uses a manual fix first: a "Wrong song? Paste link" entry in matches.json keyed by the catalog id itself
  ("sp:<id>", never the shared "q:artist|title" key, where "Song (Live)" and "Song" collide);
- else a recent match of this very catalog id (in memory, bounded, re-checked against the source being on);
- else searches the enabled audio sources (YouTube, then Monochrome), at most MAX_QUERIES searches of CANDIDATES
  results, and keeps what matching.best accepts under stricter rules: the artist must be known and alike, the
  version words (live, remix, sped up, ...) must agree, and a known duration must be within DURATION_GAP (a 30 s
  preview or an extended mix is another recording);
- resolves that track on its own source (passing `turn` through) and returns the source's entry with `matched`
  {id, source, score, origin}: the stream is the audio source's, never the catalog's metadata or preview URL.

The catalog id stays the track's id everywhere (likes, queue, history); only the stream comes from the match.
Only "yt" and "mc" are audio sources here, so a catalog source can never resolve through another catalog source.
No lock is held while a search or resolve runs.

The streamer's hooks reach the audio source the stream really came from:
- `usable` and `failed` go by the entry's own `matched` {id, source, origin}: this catalog track's origin, a
  canonical yt/mc id and that id's own source, still on. Anything else is not trusted: `usable` says False (the
  entry is resolved again) and `failed` tells no one. A late failure of an older match's entry goes to that older
  match, never to the newer choice. So the streamer must keep `matched` (at least id, source and origin) on the
  entries it caches and hands back to these hooks.
- `usable` also says False for an entry of another song than the manual fix (on its source, which is on): a
  "Wrong song?" fix doesn't touch the streamer's cache, and the fix wins over what was playing.
- `forget` goes to what the next resolve would play: the manual fix, else the recent match.
A search that started before `forget` or `clear` never publishes its match afterwards, and a failed resolve drops
only the very recent match it read (a generation token, not the id: a newer remembering of the same id stays).
"""
import itertools
import logging
import threading
import time
from collections import OrderedDict

import matching
import store

logger = logging.getLogger(__name__)

AUDIO_KEYS = ("yt", "mc")  # chip order: YouTube first, Monochrome when YouTube had nothing near-certain
MAX_QUERIES = 2            # searches per match: title + artist on each audio source, else title alone
CANDIDATES = 10            # search results scored per query
ACCEPT = 0.45              # the match plays in place of what the user picked: /api/replace's stricter floor
STOP = 0.93
DURATION_GAP = 10          # seconds, when both sides know the length
CACHE_MAX = 1000
CACHE_TTL = 6 * 3600       # YouTube ids die: re-match now and then
# A lyric or music video is the same song; every other version word must be on both sides or neither.
STRICT_VERSIONS = frozenset(matching.VERSION_WORDS) - {"music video", "lyric video"}


class CatalogError(Exception):
    """A catalog track that can't play; `code` says why (the message is safe to show)."""
    code = "catalog"


class NoMatch(CatalogError):
    code = "no_match"


class SourceUnavailable(CatalogError):
    code = "source_unavailable"


_cache = OrderedDict()  # (catalog key, native id) -> {"key", "native", "id", "score", "at", "gen"}
_fences = OrderedDict()  # (catalog key, native id) -> generation of its last forget: older searches don't publish
_floor = 0               # no search that started at or before this generation publishes (clear, evicted fences)
_gens = itertools.count(1)
_lock = threading.Lock()


def _on(src):
    try:
        return bool(src.enabled())
    except Exception:
        return False


def _audio_sources():
    """{key: source} of the audio sources that are registered and on right now."""
    import sources  # function-local: sources/__init__ may register the catalog sources that import this module
    out = {}
    for key in AUDIO_KEYS:
        src = sources.get(key)
        if src is not None and src.key == key and not getattr(src, "catalog_only", False) and _on(src):
            out[key] = src
    return out


def _split(tid):
    """(key, native id) of a canonical yt/mc id, else None."""
    if not isinstance(tid, str) or store.track_id(tid) != tid:
        return None
    key = store.source_of(tid)
    if key not in AUDIO_KEYS:
        return None
    return key, (tid if key == "yt" else tid[3:])


def _pinned(origin, audio):
    """The manual fix for the catalog id, when it points at an audio source that is on."""
    try:
        hit = matching.cached(origin)
    except Exception as e:
        logger.warning(f"catalog match: reading manual fixes failed: {type(e).__name__}")
        return None
    if not hit or not hit.get("manual"):
        return None
    parts = _split(hit.get("id"))
    if not parts or parts[0] not in audio:
        return None
    return {"key": parts[0], "native": parts[1], "id": hit["id"], "score": None, "manual": True}


def _recent(cat_key, native_id, audio, now):
    with _lock:
        e = _cache.get((cat_key, native_id))
        if e is None:
            return None
        if now - e["at"] > CACHE_TTL or e["key"] not in audio or _split(e["id"]) != (e["key"], e["native"]):
            del _cache[(cat_key, native_id)]
            return None
        _cache.move_to_end((cat_key, native_id))
        return dict(e)


def _start():
    """The generation a search starts at, for `_remember`."""
    with _lock:
        return next(_gens)


def _remember(cat_key, native_id, pick, now, started):
    """Keep `pick` as the recent match unless `forget` or `clear` ran since its search started."""
    with _lock:
        if started <= _floor or started <= _fences.get((cat_key, native_id), 0):
            return
        pick["gen"] = next(_gens)
        _cache[(cat_key, native_id)] = {"key": pick["key"], "native": pick["native"], "id": pick["id"],
                                        "score": pick["score"], "at": now, "gen": pick["gen"]}
        _cache.move_to_end((cat_key, native_id))
        while len(_cache) > CACHE_MAX:
            _cache.popitem(last=False)


def _fence(cat_key, native_id):
    """Searches of this track that are still running don't publish their match."""
    global _floor
    with _lock:
        _fences[(cat_key, native_id)] = next(_gens)
        _fences.move_to_end((cat_key, native_id))
        while len(_fences) > CACHE_MAX:
            _floor = max(_floor, _fences.popitem(last=False)[1])  # bounded: an evicted fence fences every search


def _drop(cat_key, native_id, pick):
    """Forget the recent match when it is still `pick`'s very one (a manual fix or a newer match stays)."""
    with _lock:
        e = _cache.get((cat_key, native_id))
        if e is not None and pick.get("gen") is not None and e["gen"] == pick["gen"]:
            del _cache[(cat_key, native_id)]


def _query(source, native_id):
    try:
        info = source.info(native_id) or {}
    except Exception as e:
        raise SourceUnavailable(f"{source.name} couldn't look this song up ({type(e).__name__})") from e
    q = matching.fields({"title": info.get("title"), "artist": info.get("artist"), "album": info.get("album"),
                         "duration": info.get("duration")})
    if not q["title"] or not q["artist"]:
        raise SourceUnavailable(f"{source.name} couldn't look this song up")
    return q


def acceptable(query, candidate):
    """Whether `candidate` may play as `query`: a known, alike artist; the same version words; a close length."""
    q, c = matching.fields(query), matching.fields(candidate)
    qa, ca = matching.norm_artist(q["artist"]), matching.norm_artist(c["artist"])
    if not qa or not ca or matching.dice(qa, ca) < matching.ARTIST_SAME:
        return False
    if (matching.versions(q["title"]) ^ matching.versions(c["title"])) & STRICT_VERSIONS:
        return False
    if q["duration"] is not None and c["duration"] is not None and abs(q["duration"] - c["duration"]) > DURATION_GAP:
        return False
    return True


def _candidates(found, key):
    out = []
    for c in (found or [])[:CANDIDATES]:
        if isinstance(c, dict) and _split(c.get("id")) and store.source_of(c["id"]) == key:
            out.append(c)
    try:
        import blocklist  # the user's blocked artists / songs never play, matched or not
        out = blocklist.filter_tracks(out)
    except Exception as e:
        logger.warning(f"catalog match: blocklist unavailable: {type(e).__name__}")
    return out


def _search(source, native_id, audio):
    query = _query(source, native_id)
    full = matching.search_text(query)
    title_only = matching.search_text({"title": query["title"]})
    plan = [(s, full) for s in audio.values()] + [(s, title_only) for s in audio.values() if title_only != full]
    plan = plan[:MAX_QUERIES]
    best, failures = None, []
    for src, text in plan:
        try:
            found = src.search(text, CANDIDATES)
        except Exception as e:
            failures.append(f"{src.name}: {type(e).__name__}")
            continue
        pool = [c for c in _candidates(found, src.key) if acceptable(query, c)]
        hit = matching.best(query, pool, ACCEPT, STOP, same_artist=True)
        if hit and (best is None or hit[1] > best[1]):
            best = (hit[0], hit[1], src.key)
        if best and best[1] >= STOP:
            break
    if best is None:
        if failures and len(failures) == len(plan):
            raise SourceUnavailable("Couldn't search for this song: " + "; ".join(failures))
        raise NoMatch(f"No playable match for this {source.name} song")
    track, score, key = best
    key, native = _split(track["id"])
    return {"key": key, "native": native, "id": track["id"], "score": score, "manual": False}


def resolve_catalog(source, native_id, turn=None):
    """The audio source's stream entry for the catalog track `native_id` of `source`, plus `matched`
    {id, source, score, origin}. Raises NoMatch or SourceUnavailable (never returns a metadata or preview URL)."""
    if getattr(source, "key", None) in AUDIO_KEYS:
        raise CatalogError(f"{source.key} is an audio source, not a catalog")
    origin = source.track_id(native_id)
    audio = _audio_sources()
    if not audio:
        raise SourceUnavailable("Turn on YouTube or Monochrome to play catalog songs")
    t0, now = time.monotonic(), time.time()
    started = _start()
    pick = _pinned(origin, audio)
    how = "manual" if pick else "cached"
    pick = pick or _recent(source.key, native_id, audio, now)
    if pick is None:
        how = "search"
        pick = _search(source, native_id, audio)
        _remember(source.key, native_id, pick, now, started)
    src = audio[pick["key"]]
    try:
        entry = src.resolve(pick["native"], turn=turn)
    except Exception:
        _drop(source.key, native_id, pick)  # a dead upload: the next try matches afresh
        raise
    if not isinstance(entry, dict) or not isinstance(entry.get("url"), str) \
            or not entry["url"].startswith(("https://", "http://")):
        _drop(source.key, native_id, pick)
        raise SourceUnavailable(f"{src.name} gave no stream for the match")
    logger.info(f"catalog match origin={origin} id={pick['id']} source={pick['key']} how={how} "
                f"score={pick['score']} ms={int((time.monotonic() - t0) * 1000)}")
    out = dict(entry)
    out["matched"] = {"id": pick["id"], "source": pick["key"], "score": pick["score"], "origin": origin}
    return out


def matched(source, native_id):
    """(audio source, native id) the catalog track's next resolve would play without searching: its manual fix,
    else its recent match, while that source is on. Else None."""
    audio = _audio_sources()
    pick = _pinned(source.track_id(native_id), audio) or _recent(source.key, native_id, audio, time.time())
    return (audio[pick["key"]], pick["native"]) if pick else None


def resolved_from(source, native_id, entry):
    """(audio source, native id) `entry` was resolved from: its `matched` names this catalog track as origin and a
    canonical yt/mc id with that id's own source, which is on. Else None: never a hook target to trust."""
    m = entry.get("matched") if isinstance(entry, dict) else None
    if not isinstance(m, dict) or m.get("origin") != source.track_id(native_id):
        return None
    parts = _split(m.get("id"))
    if not parts or m.get("source") != parts[0]:
        return None
    src = _audio_sources().get(parts[0])
    return (src, parts[1]) if src else None


def usable(source, native_id, entry):
    m = resolved_from(source, native_id, entry)
    if not m:
        return False
    pin = _pinned(source.track_id(native_id), _audio_sources())
    if pin and (pin["key"], pin["native"]) != (m[0].key, m[1]):
        return False  # a manual fix made since this entry was resolved
    return bool(m[0].usable(m[1], entry))


def failed(source, native_id, entry, verdict):
    m = resolved_from(source, native_id, entry)
    if m:
        m[0].failed(m[1], entry, verdict)


def forget(source, native_id):
    _fence(source.key, native_id)
    m = matched(source, native_id)
    if m:
        m[0].forget(m[1])


def clear():
    """Forget every recent match; searches still running don't publish theirs (tests, a catalog's own clear)."""
    global _floor
    with _lock:
        _cache.clear()
        _fences.clear()
        _floor = next(_gens)
