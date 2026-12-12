"""Lyrics fragment search (GET /api/search/lyrics): the songs whose lyrics contain a phrase the user remembers.

LRCLIB's /api/search matches titles, artists and albums, not lyric text (https://lrclib.net/docs), so the phrase is
never searched there. Instead:

- discovery: YouTube Music's song search with the phrase, at most CANDIDATES songs (ytmusic.search);
- verification: each candidate's lyrics must hold the phrase as contiguous words once both are normalised (`words`:
  Unicode compatibility forms, case, accents on Latin letters, apostrophes, punctuation and spacing don't count;
  LRC stamps and section tags are dropped; a phrase may run over a line break). The lyrics come from the lyrics
  cache when it already answers for that YouTube id (read only: lyrics.cached), else from LRCLIB by the candidate's
  own signature (/get, then /search by title + artist), keeping only records of the very same song (`_same_song`:
  the same normalised title and artist, version words and length). An instrumental record, no record, or a record
  without the phrase leaves the candidate out;
- mapping: for a selected source other than YouTube, the verified song is searched on that source and kept only
  when exactly one canonical id is the same song (`pick`); that result keeps its own canonical id. A result that is
  missing or ambiguous (two ids alike) leaves the song out: the selected source never silently becomes YouTube.

Results are deduplicated by canonical id, in discovery order.

Bounds. At most WORKERS jobs (one per candidate: verify, then map) run at once, on a fixed pool, so threads can't
pile up; the discovery runs on its own pool of SLOTS threads. At most SLOTS searches hold work at once: a search's
slot is given back only when every job it started has finished or was cancelled, not when its answer is sent, so a
slow source can't stack up work behind answered requests (a search that finds no free slot is Busy). The answer
waits at most BUDGET_S: nothing is submitted after the deadline, jobs not started by then are cancelled, a running
job checks the deadline before each request, and LRCLIB requests get what is left as their timeout. A deadline with
nothing verified is a retryable failure, never an empty answer. The lyrics chain (25 s, four sources) is never run
from here; LRCLIB's pause after a 401/403/429 is shared with it.

A definitive LRCLIB answer for a YouTube id (its normalised texts, or none) is remembered for VERDICT_TTL, bounded;
a failure or a cut is never remembered.
"""
import logging
import threading
import time
import unicodedata
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor, wait

import requests

import errors
import lyrics
import lyrics_providers as P
import matching
import sources
import store
import ytmusic
from sources import catalog_matching

logger = logging.getLogger(__name__)

MIN_WORDS = 3
MAX_CHARS = 200
CANDIDATES = 5          # songs discovered per phrase
MAP_LIMIT = 5           # results asked of the selected source per verified song
WORKERS = 2             # verification jobs running at once, over all searches
SLOTS = 2               # searches holding work at once
BUDGET_S = 8.0          # the whole answer
MARGIN_S = 0.5          # kept for building the answer after the last wait
DURATION_SLACK = 5      # an LRCLIB record further off than this (seconds) is another recording
AMBIGUITY = 0.05        # another acceptable result ranked this close to the best makes the mapping ambiguous
VERDICT_TTL = 3600
VERDICT_MAX = 256
RETRY_AFTER = 2         # seconds, on a retryable failure

_APOSTROPHES = str.maketrans("", "", "'‘’ʼ`´")


class SearchError(Exception):
    """A typed failure: {error, code, reason, retryable} with `http_status`."""

    def __init__(self, code, message, http_status, retryable, reason=""):
        super().__init__(message)
        self.code, self.http_status, self.retryable, self.reason = code, http_status, retryable, reason

    def body(self):
        return {"error": str(self), "code": self.code, "reason": self.reason, "retryable": self.retryable}


def _invalid(message):
    return SearchError("invalid_query", message, 400, False)


def _transient(reason):
    return SearchError("lyrics_search_unavailable", "Couldn't check lyrics right now, try again", 503, True, reason)


class _Cut(Exception):
    """The deadline passed before this step could start."""


# ---------- normalising ----------

def _fold_latin(text):
    """Accents off Latin letters only: "Corazón" -> "corazon", while Devanagari vowel signs, Japanese dakuten and
    the like (combining marks too) keep the word they are part of."""
    out, latin = [], False
    for ch in unicodedata.normalize("NFD", text):
        if unicodedata.category(ch) == "Mn":
            if latin:
                continue
        else:
            latin = "LATIN" in unicodedata.name(ch, "")
        out.append(ch)
    return unicodedata.normalize("NFC", "".join(out))


def words(text):
    """The normalised words of `text`: NFKC, case-folded, Latin accents off, apostrophes dropped ("don't" = "dont"),
    and anything that is not a letter, digit or combining mark a separator."""
    text = _fold_latin(unicodedata.normalize("NFKC", str(text or "")).casefold()).translate(_APOSTROPHES)
    out, cur = [], []
    for ch in text:
        if unicodedata.category(ch)[0] in "LNM":
            cur.append(ch)
        elif cur:
            out.append("".join(cur))
            cur = []
    if cur:
        out.append("".join(cur))
    return out


def lyric_words(text):
    """The words of a lyrics text, LRC stamps, word tags and leading [Section] tags dropped, lines joined."""
    return " ".join(words(P.plain_of(text) or ""))


def contains(haystack, phrase):
    """Whether the joined words `haystack` hold the joined words `phrase` as whole, contiguous words."""
    return bool(phrase) and f" {phrase} " in f" {haystack} "


def phrase_of(q):
    """The joined words of query `q`; SearchError (400) when it is too short or too long to search."""
    q = str(q or "").strip()
    if len(q) > MAX_CHARS:
        raise _invalid(f"Type at most {MAX_CHARS} characters")
    found = words(q)
    if len(found) < MIN_WORDS:
        raise _invalid(f"Type at least {MIN_WORDS} words of the lyrics")
    return " ".join(found)


# ---------- verification ----------

_verdicts = OrderedDict()  # YouTube id -> (time.monotonic(), [joined words of each lyrics text])
_verdicts_lock = threading.Lock()


def _remembered(video_id):
    with _verdicts_lock:
        hit = _verdicts.get(video_id)
        if hit is None or time.monotonic() - hit[0] > VERDICT_TTL:
            return None
        return hit[1]


def _remember(video_id, texts):
    with _verdicts_lock:
        _verdicts[video_id] = (time.monotonic(), texts)
        _verdicts.move_to_end(video_id)
        while len(_verdicts) > VERDICT_MAX:
            _verdicts.popitem(last=False)


def clear():
    with _verdicts_lock:
        _verdicts.clear()


def _texts_of(found):
    """The joined words of an answer's synced and plain texts (an instrumental has none)."""
    out = []
    for k in ("plain", "synced"):
        text = (found or {}).get(k)
        if isinstance(text, str) and text.strip():
            joined = lyric_words(text)
            if joined and joined not in out:
                out.append(joined)
    return out


def _identical(query, other):
    """Whether `other` carries the very title and artist of `query` once normalised (matching.norm_title /
    norm_artist), both known: "Lover" is not "Love", "Tailor Swift" is not "Taylor Swift"."""
    q, o = matching.fields(query), matching.fields(other)
    title, artist = matching.norm_title(q["title"]), matching.norm_artist(q["artist"])
    return (bool(title and artist) and matching.norm_title(o["title"]) == title
            and matching.norm_artist(o["artist"]) == artist)


def _same_song(query, rec):
    """Whether LRCLIB record `rec` is the candidate's song: the same normalised title and artist, the same strict
    version words, and a length within DURATION_SLACK when both know it."""
    if not isinstance(rec, dict):
        return False
    other = {"title": rec.get("trackName"), "artist": rec.get("artistName"), "duration": rec.get("duration")}
    if not (_identical(query, other) and catalog_matching.acceptable(query, other)
            and matching.plausible(query, other)):
        return False
    a, b = query["duration"], matching.fields(other)["duration"]
    return a is None or b is None or abs(a - b) <= DURATION_SLACK


def _lrclib_texts(query, deadline):
    """The joined words of the candidate's LRCLIB lyrics: the signature match first, then the title + artist search
    (metadata only). [] when LRCLIB has no lyrics for this song. Raises on a failure or the deadline."""
    if not lyrics.lrclib_ready():
        raise _transient("lrclib_paused")
    params = {"track_name": query["title"], "artist_name": query["artist"]}
    if query["album"]:
        params["album_name"] = query["album"]
    if query["duration"] and 1 <= query["duration"] <= 3600:
        params["duration"] = round(query["duration"])
    rec = lyrics.get_within("/get", params, deadline)
    out = _texts_of(lyrics._found(rec, query["duration"])) if _same_song(query, rec) else []
    if out:
        return out
    if time.monotonic() >= deadline:
        raise _Cut
    found = lyrics.get_within("/search", {"track_name": lyrics._bare(query["title"]), "artist_name": query["artist"]},
                              deadline)
    for rec in found if isinstance(found, list) else []:
        if _same_song(query, rec):
            for t in _texts_of(lyrics._found(rec, query["duration"])):
                if t not in out:
                    out.append(t)
    return out


def _texts(candidate, query, deadline):
    vid = candidate["id"]
    hit = _remembered(vid)
    if hit is not None:
        return hit
    cached = lyrics.cached(vid)
    if cached is False:
        return []  # the chain asked every source not long ago and none had lyrics
    if cached:
        return _texts_of(cached)  # an instrumental hit has none
    texts = _lrclib_texts(query, deadline)
    _remember(vid, texts)
    return texts


# ---------- mapping onto the selected source ----------

def _eligible(query, c, key):
    return (isinstance(c, dict) and isinstance(c.get("id"), str) and store.track_id(c["id"]) == c["id"]
            and store.source_of(c["id"]) == key and _identical(query, c) and catalog_matching.acceptable(query, c)
            and matching.plausible(query, c) and matching.score(query, c)[0] >= catalog_matching.ACCEPT)


def pick(query, found, key):
    """The one result of source `key` that is the song `query`, else None: none acceptable, or another acceptable
    result with a different canonical id ranked within AMBIGUITY of the best (alike metadata and length included:
    which of the two ids is the song can't be told). The same id listed twice is one result."""
    pool = []
    for i, c in enumerate(found or []):
        if _eligible(query, c, key):
            pool.append((-matching.score(query, c)[1], i, c))
    if not pool:
        return None
    pool.sort(key=lambda r: (r[0], r[1]))
    best_rank, _, best = pool[0]
    for rank, _, c in pool[1:]:
        if c["id"] != best["id"] and -rank >= -best_rank - AMBIGUITY:
            return None
    return best


def _map(src, query, deadline):
    if time.monotonic() >= deadline:
        raise _Cut
    return pick(query, src.search(matching.search_text(query), MAP_LIMIT), src.key)


# ---------- one search ----------

class _Slot:
    """A search's hold on one of the SLOTS: given back once the request and every job it started are done."""

    _lock = threading.Lock()
    active = 0

    def __init__(self):
        with _Slot._lock:
            if _Slot.active >= SLOTS:
                raise SearchError("lyrics_search_unavailable", "Too many lyrics searches at once, try again", 503,
                                  True, "busy")
            _Slot.active += 1
        self.pending, self.lock = 1, threading.Lock()

    def hold(self, future):
        with self.lock:
            self.pending += 1
        future.add_done_callback(lambda _: self.release())

    def release(self):
        with self.lock:
            self.pending -= 1
            done = self.pending == 0
        if done:
            with _Slot._lock:
                _Slot.active -= 1


_discovery = ThreadPoolExecutor(max_workers=SLOTS, thread_name_prefix="reef-lyrics-discover")
_pool = ThreadPoolExecutor(max_workers=WORKERS, thread_name_prefix="reef-lyrics-verify")


def _job(candidate, phrase, src, deadline):
    """("found", track) | ("out", why) | ("retry", reason) | ("failed", exception of the selected source)."""
    try:
        if time.monotonic() >= deadline:
            raise _Cut
        query = matching.fields(candidate)
        if not query["title"] or not query["artist"]:
            return "out", "unknown"
        if not any(contains(t, phrase) for t in _texts(candidate, query, deadline)):
            return "out", "unverified"
        if src.key == "yt":
            return "found", dict(candidate)
        try:
            mapped = _map(src, query, deadline)
        except _Cut:
            raise
        except Exception as e:
            return "failed", e
        return ("found", {**mapped, "source": mapped.get("source") or src.key}) if mapped else ("out", "unmapped")
    except _Cut:
        return "retry", "deadline"
    except SearchError as e:
        return "retry", e.reason
    except (TimeoutError, requests.Timeout):
        return "retry", "timeout"
    except P.Blocked:
        return "retry", "rate_limited"
    except (requests.RequestException, ValueError) as e:
        return "retry", "network" if isinstance(e, requests.ConnectionError) else "lrclib_error"
    except Exception as e:
        logger.warning(f"lyrics search: verification failed: {type(e).__name__}: {errors.message(e, 160)}")
        return "retry", "internal"


def _discovered(phrase_text, slot, deadline):
    future = _discovery.submit(ytmusic.search, phrase_text, CANDIDATES)
    slot.hold(future)
    done, _ = wait([future], timeout=max(0.0, deadline - time.monotonic()))
    if not done:
        raise _transient("deadline")
    try:
        return future.result()[:CANDIDATES]
    except Exception as e:
        block = errors.classify_exc(e)
        logger.warning(f"lyrics search: discovery failed: {errors.message(e, 160)!r}")
        raise SearchError("discovery_unavailable", "YouTube Music search failed, try again", 503, True,
                          "rate_limited" if block == "RATE_LIMITED" else "network") from None


def source_of(source_key):
    """The enabled source to search: `source_key`, or the default source (sources.default_key, as /api/search) when
    it is missing or empty. SearchError (400) for an unknown or disabled one."""
    src = sources.provider(source_key or sources.default_key())
    if src is None:
        raise SearchError("unknown_source", "unknown source", 400, False)
    if not src.enabled():
        raise SearchError("source_disabled", "source not enabled", 400, False)
    return src


def search(q, source_key=None):
    """Track dicts (as /api/search returns them, before kept marks) of the songs on source `source_key` (default:
    the default source) whose lyrics hold the phrase `q`, [] when none does. SearchError: a bad query or source,
    discovery or LRCLIB off or paused, busy, the deadline, or nothing verified while something failed (retryable);
    errors.ProviderFailure: a signed source's own failure."""
    start = time.monotonic()
    deadline = start + BUDGET_S - MARGIN_S
    phrase = phrase_of(q)
    src = source_of(source_key)
    if not ytmusic.enabled():
        raise SearchError("discovery_unavailable", "Lyrics search needs YouTube Music (REEF_YTMUSIC=0)", 503, False,
                          "ytmusic_off")
    if not lyrics.lrclib_on():
        raise SearchError("lyrics_unavailable", "Lyrics search needs LRCLIB among the lyrics sources", 503, True,
                          "lrclib_off")
    if not lyrics.lrclib_ready():
        raise _transient("lrclib_paused")
    slot = _Slot()
    jobs, retry = [], []
    try:
        candidates = _discovered(str(q).strip(), slot, deadline)
        if time.monotonic() >= deadline:
            raise _transient("deadline")  # discovery took the whole budget: nothing could be verified
        for c in candidates:
            if not isinstance(c, dict) or not isinstance(c.get("id"), str) or not store.VIDEO_ID.match(c["id"]):
                continue
            if time.monotonic() >= deadline:
                retry.append("deadline")  # never schedule work after the deadline
                break
            future = _pool.submit(_job, c, phrase, src, deadline)
            slot.hold(future)
            jobs.append(future)
        wait(jobs, timeout=max(0.0, deadline - time.monotonic()))
    finally:
        slot.release()
    out, seen, failures = [], set(), []
    for future in jobs:
        if not future.done():
            future.cancel()  # not started yet: it never runs; running: its own deadline checks end it
            retry.append("deadline")
            continue
        status, value = future.result()
        if status == "found":
            if value["id"] not in seen:
                seen.add(value["id"])
                out.append(value)
        elif status == "retry":
            retry.append(value)
        elif status == "failed":
            failures.append(value)
    logger.info(f"lyrics search source={src.key} candidates={len(jobs)} found={len(out)} retry={','.join(retry)} "
                f"failed={len(failures)} ms={int((time.monotonic() - start) * 1000)}")
    if out:
        return out
    for e in failures:
        typed = sources.failure(src.key, e)
        if typed is not None:
            raise typed
    if retry or failures:
        reason = retry[0] if retry else "source_unavailable"
        raise _transient("rate_limited" if "rate_limited" in retry else reason)
    return []
