"""Which YouTube Music song plays for a song of another catalogue, found ahead of time (`yt_links.json`): Home's
Spotify charts and playlists (spotify_home.py), and liked or played songs of other providers that Home shows (home.py).

A key is the original track id ("sp:<id>", "sc:<id>", ...). Its entry is a link {id, at, score, track} or a miss
{id: None, at}: nothing on YouTube Music was surely that song. A link is stricter than /api/match: YouTube Music songs
only, catalog_matching's rules (a known alike artist, the same version words, a length within 10 s), plus TITLE_MIN and
SCORE_MIN. A manual "Wrong song?" fix for the key (matches.json) always wins. matches.json itself is never written here:
its automatic entries are bounded, and Home's songs would push imports' matches out.

Nothing here asks the network by itself: `find` searches with the function it is given (the background worker's).
Changes are written every SAVE_EVERY of them and on `flush`, so a long pass doesn't rewrite the file per song.
"""
import config
import matching
import store
from sources import catalog_matching

LINK_TTL = 30 * 86400   # a link is looked up again after this (YouTube ids die); the old one is used meanwhile
MISS_TTL = 7 * 86400
KEEP = 45 * 86400       # an entry nothing uses any more goes after this
LINKS_MAX = 5000
SAVE_EVERY = 25
CANDIDATES = 10
TITLE_MIN, SCORE_MIN = 0.8, 0.8
_TEXT = ("title", "album", "album_id", "thumb")

_file = store.JsonFile(lambda: config.YT_LINKS_FILE, dict)
_dirty = 0


def query(title, artist, duration=None, explicit=None):
    return {"title": title or "", "artist": artist or "", "duration": duration, "explicit": explicit}


def find(q, search):
    """(track, score) of the YouTube Music song `q` surely is, else None. `search(text, limit)` is asked once, or twice
    when title + artist finds nothing sure. Raises what it raises."""
    if not q["title"] or not q["artist"]:
        return None
    texts = list(dict.fromkeys((matching.search_text(q), matching.search_text({"title": q["title"]}))))
    title = matching.norm_title(q["title"])
    for text in texts:
        pool = [c for c in search(text, CANDIDATES) or []
                if isinstance(c, dict) and store.VIDEO_ID.match(str(c.get("id") or ""))
                and catalog_matching.acceptable(q, c)
                and matching.dice(title, matching.norm_title(c.get("title"))) >= TITLE_MIN]
        if q.get("explicit") is not None:  # the same cut first: equal scores go to the earlier candidate
            pool.sort(key=lambda c: bool(c.get("explicit")) != q["explicit"])
        found = matching.best(q, pool, SCORE_MIN, same_artist=True)
        if found:
            return found
    return None


def _entry(key):
    with _file.lock:
        e = _file.load().get(key)
        return e if isinstance(e, dict) else None


def settled(key, now):
    """Whether `key` needs no lookup now: a recent link, or a recent miss."""
    e = _entry(key)
    if e is None:
        return False
    at = e.get("at") if isinstance(e.get("at"), (int, float)) else 0
    return now - at < (LINK_TTL if e.get("id") else MISS_TTL)


def record(key, found, now):
    """Store `find`'s answer for `key`. A link whose refresh finds nothing is kept."""
    global _dirty
    with _file.lock:
        data = _file.load()
        old = data.get(key)
        if found:
            t, score = found
            track = {k: t[k] for k in _TEXT if isinstance(t.get(k), str) and t[k]}
            track.update(channel=t.get("channel") or "", duration=t.get("duration"),
                         artists=[{"name": a.get("name"), "id": a.get("id")} for a in t.get("artists") or []
                                  if isinstance(a, dict) and a.get("name")])
            data[key] = {"id": t["id"], "at": now, "score": score, "track": track}
        elif isinstance(old, dict) and old.get("id"):
            data[key] = {**old, "at": now}
        else:
            data[key] = {"id": None, "at": now}
        _dirty += 1
        if _dirty >= SAVE_EVERY:
            flush()


def flush():
    global _dirty
    with _file.lock:
        if _dirty:
            _file.save(_file.load())
            _dirty = 0


def prune(used, now):
    """Drop entries nothing in `used` (keys) needs any more: old ones, then the oldest past LINKS_MAX."""
    global _dirty
    with _file.lock:
        data = _file.load()

        def at(k):
            return data[k].get("at") or 0 if isinstance(data[k], dict) else 0
        spare = sorted((k for k in data if k not in used), key=at)
        over = max(0, len(data) - LINKS_MAX)
        gone = [k for n, k in enumerate(spare) if n < over or now - at(k) > KEEP]
        for k in gone:
            del data[k]
        _dirty += len(gone)
    flush()


def get(key):
    """(YouTube id, what YouTube Music calls it) for `key`: the manual fix, else the link. None when there is none."""
    pin = matching.cached(key)
    if pin and pin.get("manual") and store.source_of(pin["id"]) == "yt":
        return pin["id"], pin.get("track") or {}
    e = _entry(key)
    if not e or not e.get("id") or not store.VIDEO_ID.match(str(e["id"])):
        return None
    return e["id"], e.get("track") or {}


def play_as(track):
    """A copy of `track` under its YouTube id, `origin_id` naming the original, or None when it has no link. The names
    stay the original's; the length and the cover are the recording's that plays, artist ids are YouTube's."""
    hit = get(track["id"])
    if hit is None:
        return None
    vid, yt = hit
    out = {k: v for k, v in track.items() if k not in ("album_id", "thumb", "art", "nd_id", "isrc")}
    ids = {matching.norm_artist(a.get("name")): a.get("id") for a in yt.get("artists") or [] if isinstance(a, dict)}
    names = [a["name"] for a in track.get("artists") or [] if isinstance(a, dict) and a.get("name")]
    if not names:
        names = [a["name"] for a in yt.get("artists") or [] if isinstance(a, dict) and a.get("name")]
    out.update(id=vid, source="yt", origin_id=track["id"], duration=yt.get("duration") or track.get("duration"),
               artists=[{"name": n, "id": ids.get(matching.norm_artist(n))} for n in names],
               album=yt.get("album") or track.get("album"), album_id=yt.get("album_id"),
               thumb=yt.get("thumb") or f"https://i.ytimg.com/vi/{vid}/mqdefault.jpg")
    return out


def covers():
    """[(YouTube id, cover URL)] of every link."""
    with _file.lock:
        return [(e["id"], (e.get("track") or {}).get("thumb")) for e in _file.load().values()
                if isinstance(e, dict) and e.get("id")]
