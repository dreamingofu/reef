"""Home's charts, moods and genres: real Spotify playlists, played as YouTube audio.

Spotify's public Top 50 charts (CHARTS) and two of its editorial playlists per mood or genre (CATEGORIES) are read from
their embed pages (spotify_embed.py) and each song is linked to its YouTube Music song ahead of time (yt_links.py). One
background thread does all of it, one request at a time (`step`), in the order a listener meets it: the chosen chart's
top songs, Home's newest songs of other providers (home.foreign), the first songs of every playlist, then the rest.
The requests Home, the mood pages, the chart and the playlist pages make only read what is stored, and nothing asks for
a stream before a song is played.

What is served keeps Spotify's order, titles, artists and explicit flags. A song nothing on YouTube Music surely matches
is left out (a chart keeps Spotify's rank numbers, so the gap shows). When Spotify or YouTube Music can't be asked the
stored copy stays and the worker backs off; no other provider's charts or moods ever stand in.

The `spotify_home` setting turns the playlists off: then Spotify isn't asked and nothing stored of it is served (Home's
own songs are still linked: that only asks YouTube Music). It is on by default, without
the Spotify search source (`spotify_web`), unless Spotify was turned off outright (settings.spotify_home_default).
"""
import logging
import threading
import time
from collections import OrderedDict

import blocklist
import config
import settings
import spotify_embed
import store
import yt_links
import ytmusic

logger = logging.getLogger(__name__)

CHART_TTL = 6 * 3600     # Spotify updates its Top 50s daily
MOOD_TTL = 24 * 3600
SONGS_MAX = 50           # songs read of a playlist
CHART_FIRST, MOOD_FIRST = 10, 3  # songs linked before anything else is
PASSES = (10, 25, SONGS_MAX)     # then every list up to here, in turn
EXTRA_FIRST, EXTRA_MAX = 10, 300  # songs of home.foreign linked before the moods, and in all
WANTED_MAX = 3           # charts of other countries kept because someone asked
GAP = 0.5                # seconds between two requests
IDLE = 60
BOOT_DELAY = 5
RETRY_S, PAUSE_MAX = 1800, 3600  # one thing that failed waits RETRY_S; failures in a row pause everything longer
PRUNE_EVERY = 24 * 3600

# country -> (name, Spotify's "Top 50 - <country>" playlist)
CHARTS = {
    "ZZ": ("Global", "37i9dQZEVXbMDoHDwVN2tF"),
    "AR": ("Argentina", "37i9dQZEVXbMMy2roB9myp"), "AT": ("Austria", "37i9dQZEVXbKNHh6NIXu36"),
    "AU": ("Australia", "37i9dQZEVXbJPcfkRz0wJ0"), "BE": ("Belgium", "37i9dQZEVXbJNSeeHswcKB"),
    "BO": ("Bolivia", "37i9dQZEVXbJqfMFK4d691"), "BR": ("Brazil", "37i9dQZEVXbMXbN3EUUhlg"),
    "CA": ("Canada", "37i9dQZEVXbKj23U1GF4IR"), "CH": ("Switzerland", "37i9dQZEVXbJiyhoAPEfMK"),
    "CL": ("Chile", "37i9dQZEVXbL0GavIqMTeb"), "CO": ("Colombia", "37i9dQZEVXbOa2lmxNORXQ"),
    "DE": ("Germany", "37i9dQZEVXbJiZcmkrIHGU"), "DK": ("Denmark", "37i9dQZEVXbL3J0k32lWnN"),
    "EC": ("Ecuador", "37i9dQZEVXbJlM6nvL1nD1"), "EG": ("Egypt", "37i9dQZEVXbLn7RQmT5Xv2"),
    "ES": ("Spain", "37i9dQZEVXbNFJfN1Vw8d9"), "FI": ("Finland", "37i9dQZEVXbMxcczTSoGwZ"),
    "FR": ("France", "37i9dQZEVXbIPWwFssbupI"), "GB": ("United Kingdom", "37i9dQZEVXbLnolsZ8PSNw"),
    "GR": ("Greece", "37i9dQZEVXbJqdarpmTJDL"), "HK": ("Hong Kong", "37i9dQZEVXbLwpL8TjsxOG"),
    "ID": ("Indonesia", "37i9dQZEVXbObFQZ3JLcXt"), "IE": ("Ireland", "37i9dQZEVXbKM896FDX8L1"),
    "IN": ("India", "37i9dQZEVXbLZ52XmnySJg"), "IT": ("Italy", "37i9dQZEVXbIQnj7RRhdSX"),
    "JP": ("Japan", "37i9dQZEVXbKXQ4mDTEBXq"), "KR": ("South Korea", "37i9dQZEVXbNxXF4SkHj9F"),
    "MX": ("Mexico", "37i9dQZEVXbO3qyFxbkOE1"), "NG": ("Nigeria", "37i9dQZEVXbKY7jLzlJ11V"),
    "NL": ("Netherlands", "37i9dQZEVXbKCF6dqVpDkS"), "NO": ("Norway", "37i9dQZEVXbJvfa0Yxg7E7"),
    "PE": ("Peru", "37i9dQZEVXbJfdy5b0KP7W"), "PH": ("Philippines", "37i9dQZEVXbNBz9cRCSFkY"),
    "PL": ("Poland", "37i9dQZEVXbN6itCcaL3Tt"), "PT": ("Portugal", "37i9dQZEVXbKyJS56d1pgi"),
    "RO": ("Romania", "37i9dQZEVXbNZbJ6TZelCq"), "SE": ("Sweden", "37i9dQZEVXbLoATJ81JYXz"),
    "TH": ("Thailand", "37i9dQZEVXbMnz8KIWsvf9"), "TR": ("Turkey", "37i9dQZEVXbIVYVBNw9D5K"),
    "TW": ("Taiwan", "37i9dQZEVXbMnZEatlMSiu"), "UA": ("Ukraine", "37i9dQZEVXbKkidEfWYRuD"),
    "US": ("United States", "37i9dQZEVXbLRQDuF5jeBp"), "VE": ("Venezuela", "37i9dQZEVXbNLrliB10ZnX"),
    "VN": ("Vietnam", "37i9dQZEVXbLdGSmz6xilI"), "ZA": ("South Africa", "37i9dQZEVXbMH2jvi6jvjk"),
}

MOODS, GENRES = "Moods & moments", "Genres"
# (`params` of its page, title, section, tile colour, Spotify editorial playlists), in Home's order. Embed pages don't
# list Spotify's categories, so which playlists make up a category is fixed here; their names, covers and songs aren't.
# `params` fits /api/mood's rule (app.MOOD_PARAMS, BrowseID.moodParams on iPhone).
CATEGORIES = (
    ("spotify-pop", "Pop", GENRES, "#d9a90a", ("37i9dQZF1DXcBWIGoYBM5M", "37i9dQZF1DWUa8ZRTfalHk")),
    ("spotify-hiphop", "Hip-hop", GENRES, "#4f7fe0", ("37i9dQZF1DX0XUsuxWHRQd", "37i9dQZF1DWY4xHQp97fN6")),
    ("spotify-chill", "Chill", MOODS, "#2f8f9e", ("37i9dQZF1DX4WYpdgoIcn6", "37i9dQZF1DX889U0CL85jj")),
    ("spotify-dance", "Dance & electronic", GENRES, "#22a874", ("37i9dQZF1DX4dyzvuaRJ0n", "37i9dQZF1DX0BcQWzuB7ZO")),
    ("spotify-rock", "Rock", GENRES, "#d9603f", ("37i9dQZF1DWXRqgorJj26U", "37i9dQZF1DWZryfp6NSvtz")),
    ("spotify-feelgood", "Feel good", MOODS, "#e2577f", ("37i9dQZF1DX3rxVfibe1L0", "37i9dQZF1DXdPec7aLTmlC")),
    ("spotify-rnb", "R&B & soul", GENRES, "#7a63d6", ("37i9dQZF1DX4SBhb3fqCJd", "37i9dQZF1DX2UgsUIg75Vg")),
    ("spotify-latin", "Latin", GENRES, "#df2f78", ("37i9dQZF1DX10zKzsJ2jva", "37i9dQZF1DWY7IeIP1cdjF")),
    ("spotify-workout", "Workout", MOODS, "#b8336a", ("37i9dQZF1DX76Wlfdnj7AP", "37i9dQZF1DWUVpAXiEPK8P")),
    ("spotify-focus", "Focus", MOODS, "#4f7fe0", ("37i9dQZF1DWZeKCadgRdKQ", "37i9dQZF1DWWQRwui0ExPn")),
    ("spotify-country", "Country", GENRES, "#d9801c", ("37i9dQZF1DX1lVhptIYRda", "37i9dQZF1DWYiR2Uqcon0X")),
    ("spotify-kpop", "K-pop", GENRES, "#e2577f", ("37i9dQZF1DX9tPFwDMOaN1", "37i9dQZF1DXe5W6diBL5N4")),
)
_MOOD_LISTS = [c[4][k] for k in range(2) for c in CATEGORIES]  # every category's first playlist, then the second ones
PLAYLISTS = len(_MOOD_LISTS)
_IDS = {pid for _, pid in CHARTS.values()} | set(_MOOD_LISTS)

_file = store.JsonFile(lambda: config.SPOTIFY_HOME_FILE, dict)  # playlist id -> {title, image, at, tracks}
_lock = threading.Lock()   # the worker's bookkeeping below
_wanted = OrderedDict()    # country -> True: charts asked for besides the chosen one
_retry = {}                # playlist id / track id -> not asked again before this
_pause = {"fetch": 0.0, "link": 0.0}
_fails = {"fetch": 0, "link": 0}
_pruned = 0.0
_started = False
_wake = threading.Event()


def reset():
    """Forget the worker's state (tests)."""
    global _pruned, _started
    with _lock:
        _wanted.clear()
        _retry.clear()
        _pause.update(fetch=0.0, link=0.0)
        _fails.update(fetch=0, link=0)
        _pruned, _started = 0.0, False


def enabled():
    return bool(settings.get("spotify_home"))


def is_playlist(list_id):
    """Whether `list_id` is one of Reef's Spotify playlists (YouTube's ids never are)."""
    return list_id in _IDS


def chart_country(code):
    """`code`, or ZZ where Spotify has no Top 50."""
    return code if code in CHARTS else "ZZ"


# ---------- what is stored ----------

def _stored(pid):
    with _file.lock:
        p = _file.load().get(pid)
    return p if isinstance(p, dict) and isinstance(p.get("tracks"), list) else None


def songs(pid):
    """The playlist's songs as Spotify lists them ([] when it was never read)."""
    return (_stored(pid) or {}).get("tracks") or []


def _key(song):
    return "sp:" + song["id"]


def _item(song, rank):
    """A song as the clients get it, under its YouTube id, or None without a link."""
    return yt_links.play_as({
        "id": _key(song), "title": song["title"], "channel": ", ".join(song["artists"]),
        "artists": [{"name": a} for a in song["artists"]], "duration": song.get("duration"),
        "explicit": bool(song.get("explicit")), "rank": rank,
        "spotify_url": f"https://open.spotify.com/track/{song['id']}"})


def tracks(pid, limit=SONGS_MAX, blocked=None):
    """The playlist's linked songs in Spotify's order, `rank` being Spotify's position, without blocked artists."""
    blocked = blocked or blocklist.matcher()
    out, seen = [], set()
    if not enabled():
        return out
    for rank, song in enumerate(songs(pid), 1):
        t = _item(song, rank)
        if t and t["id"] not in seen and not blocked.track(t):
            seen.add(t["id"])
            out.append(t)
            if len(out) >= limit:
                break
    return out


def playlist(pid):
    """The playlist page (`GET /api/playlist/<id>`)."""
    p = _stored(pid) or {}
    listed, now = p.get("tracks") or [], time.time()
    waiting = sum(not yt_links.settled(_key(s), now) and yt_links.get(_key(s)) is None for s in listed)
    linked = sum(yt_links.get(_key(s)) is not None for s in listed)
    note = "From Spotify, played as YouTube audio."
    if not listed:
        note += " Its songs are on their way."
    elif waiting:
        note += f" {linked} of {len(listed)} songs ready, {waiting} on their way."
    elif linked < len(listed):
        note += f" {len(listed) - linked} of {len(listed)} songs have no sure YouTube match and are left out."
    name = next((f"Top 50 - {n}" for n, i in CHARTS.values() if i == pid), "Playlist")
    return {"id": pid, "title": p.get("title") or name, "author": "Spotify", "thumb": p.get("image"),
            "description": note, "track_count": len(listed), "tracks": tracks(pid), "source": "spotify",
            "pending": waiting, "url": f"https://open.spotify.com/playlist/{pid}"}


def categories():
    """[{title, section, color, params, art, playlists}] of the moods and genres with something to play."""
    out = []
    if not enabled():
        return out
    blocked = blocklist.matcher()
    for params, title, section, color, ids in CATEGORIES:
        lists = [{"id": pid, "title": _stored(pid)["title"], "subtitle": "Spotify", "thumb": _stored(pid).get("image")}
                 for pid in ids if tracks(pid, 1, blocked)]
        if lists:
            out.append({"title": title, "section": section, "color": color, "params": params,
                        "art": lists[0]["thumb"], "playlists": lists})
    return out


def want(code):
    """Have the worker read another country's chart (the last WANTED_MAX asked for)."""
    with _lock:
        _wanted[code] = True
        _wanted.move_to_end(code)
        while len(_wanted) > WANTED_MAX:
            _wanted.popitem(last=False)
    _wake.set()


# ---------- the worker ----------

def _due(pid, now):
    p = _stored(pid)
    at = p.get("at") if p and isinstance(p.get("at"), (int, float)) else 0
    ttl = MOOD_TTL if pid in _MOOD_LISTS else CHART_TTL
    return (not p or not 0 <= now - at < ttl) and now >= _retry.get(pid, 0)


def _tasks(extra, now):
    """What is left to ask, in order: (first pass?, "fetch", playlist id) and (first pass?, "link", (key, query)).
    What failed or is paused is left out."""
    can_fetch, can_link = now >= _pause["fetch"], now >= _pause["link"] and ytmusic.enabled()

    def link(first, key, q):
        if can_link and not yt_links.settled(key, now) and now >= _retry.get(key, 0):
            yield first, "link", (key, q)

    def listed(first, pid, limit):
        if can_fetch and _due(pid, now):
            yield first, "fetch", pid
        for s in songs(pid)[:min(limit, SONGS_MAX)]:
            yield from link(first, _key(s), yt_links.query(s["title"], s["artists"][0], s.get("duration"),
                                                           bool(s.get("explicit"))))

    def own(first, rows):
        for t in rows:
            yield from link(first, t["id"], yt_links.query(t.get("title"), t.get("channel"), t.get("duration")))

    if not enabled():
        yield from own(True, extra[:EXTRA_FIRST])
        yield from own(False, extra[EXTRA_FIRST:EXTRA_MAX])
        return
    chart = CHARTS[chart_country(settings.get("charts_country"))][1]
    with _lock:
        others = [CHARTS[c][1] for c in reversed(_wanted) if CHARTS[c][1] != chart]
    yield from listed(True, chart, CHART_FIRST)
    yield from own(True, extra[:EXTRA_FIRST])
    for pid in _MOOD_LISTS:
        yield from listed(True, pid, MOOD_FIRST)
    yield from own(False, extra[EXTRA_FIRST:EXTRA_MAX])
    for upto in PASSES:
        for pid in (chart, *others, *_MOOD_LISTS):
            yield from listed(False, pid, upto)


def _limited(e):
    return getattr(getattr(e, "response", None), "status_code", None) == 429 or "HTTP 429" in str(e)


def _failed(kind, what, e, now):
    """Not a miss: this one waits RETRY_S, and everything of its kind a while (longer for failures in a row, or what
    YouTube Music's 429 asked for)."""
    _fails[kind] += 1
    wait = min(60 * 2 ** (_fails[kind] - 1), PAUSE_MAX)
    if kind == "link" and _limited(e):
        wait = max(wait, min(ytmusic.retry_after() or 600, 6 * 3600))
    if len(_retry) > 2000:
        _retry.clear()
    _retry[what], _pause[kind] = now + RETRY_S, now + wait
    logger.warning(f"spotify home: {kind} {what} failed, waiting {wait} s: {str(e)[:160]}")


def _fetch(pid, now):
    p = spotify_embed.parse(spotify_embed.fetch(pid), pid)
    if not enabled():  # turned off meanwhile: nothing is kept
        return
    with _file.lock:
        _file.save({**_file.load(), pid: {"title": p["title"], "image": p["image"], "at": now,
                                          "tracks": p["tracks"][:SONGS_MAX]}})
    logger.info(f"spotify home: playlist {pid} songs={len(p['tracks'])}")


def step(extra=(), now=None):
    """Ask for the next thing (one embed page, or one song's search) and store it. False when nothing is due."""
    now = time.time() if now is None else now
    task = next(_tasks(extra, now), None)
    if task is None:
        return False
    _, kind, what = task
    try:
        if kind == "fetch":
            _fetch(what, now)
        else:
            what, q = what
            yt_links.record(what, yt_links.find(q, ytmusic.search), now)
        _fails[kind] = 0
    except Exception as e:
        _failed(kind, what, e, now)
    return True


def warming(extra=(), now=None):
    """Whether the worker is still at what Home shows first: `extra`'s newest songs, the chart's and the moods' first."""
    now = time.time() if now is None else now
    task = next(_tasks(extra, now), None) if _started else None
    if not task or not task[0]:
        return False
    if any(not yt_links.settled(t["id"], now) for t in extra[:EXTRA_FIRST]):
        return True
    if not enabled():
        return False
    chart = CHARTS[chart_country(settings.get("charts_country"))][1]  # a daily re-read isn't news to wait for
    return len(tracks(chart, CHART_FIRST)) < CHART_FIRST or len(categories()) < len(CATEGORIES)


def _prune(extra, now):
    """Forget playlists nothing shows any more, and links of songs that left every list."""
    global _pruned
    _pruned = now
    with _lock:
        codes = {chart_country(settings.get("charts_country")), *_wanted}
    keep = {CHARTS[c][1] for c in codes} | set(_MOOD_LISTS)
    with _file.lock:
        data = _file.load()
        if set(data) - keep:
            _file.save({k: v for k, v in data.items() if k in keep})
    yt_links.prune({_key(s) for pid in keep for s in songs(pid)} | {t["id"] for t in extra}, now)


def flush():
    yt_links.flush()


def _loop(foreign):
    time.sleep(BOOT_DELAY)
    for vid, url in yt_links.covers():  # /api/art: the album cover, not the video frame, after a restart too
        ytmusic.learn_art(vid, url)
    extra, asked = [], 0.0
    while True:
        worked = False
        try:
            if time.time() - asked > IDLE:
                extra, asked = foreign(), time.time()
            worked = step(extra)
            if not worked:
                flush()
                if time.time() - _pruned > PRUNE_EVERY:
                    _prune(extra, time.time())
        except Exception as e:
            logger.warning(f"spotify home: {str(e)[:200]}")
        if worked:
            time.sleep(GAP)
        else:
            _wake.wait(IDLE)
            _wake.clear()


def start_worker(foreign=lambda: []):
    """`foreign()` -> Home's songs of other providers, to link as well (home.foreign)."""
    global _started
    _started = True
    if not enabled():
        logger.info("spotify home: charts and moods are off (spotify_home / REEF_SPOTIFY_HOME, or Spotify turned off)")
    threading.Thread(target=_loop, args=(foreign,), daemon=True, name="reef-spotify-home").start()


def status():
    """For /api/diagnostics."""
    chart = CHARTS[chart_country(settings.get("charts_country"))][1]
    with _file.lock:
        held = len(_file.load())
    return {"enabled": enabled(), "playlists": held, "chart_songs": len(songs(chart)),
            "chart_linked": len(tracks(chart)), "warming": warming()}
