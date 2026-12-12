"""One public Spotify playlist, read from its embed page (open.spotify.com/embed/playlist/<id>), the page any website
shows in an iframe: no account, token or login. Its `__NEXT_DATA__` JSON lists the songs in playlist order with title,
artists, length and the explicit flag; it has no album and no cover per song, and at most 100 songs.

The page isn't a documented API, so everything is checked and anything unexpected raises: the caller keeps its last copy.
The HTTP rules (hosts, redirects, timeouts, body cap, retries) are the Spotify catalog client's, on a session of its own
whose cookies are dropped after every page. Only spotify_home.py's background worker calls this.
"""
import json
import re

from sources.spotify_catalog import ART_IMAGE, TRACK_ID, SpotifyCatalog

URL = "https://open.spotify.com/embed/playlist/{}"
PAGE_MAX = 2 << 20  # bytes; a 100-song page is ~0.15 MB
CHART_IMAGE = re.compile(r"https://charts-images\.scdn\.co/[A-Za-z0-9_./-]{1,200}")  # a Top 50's cover
_DATA = re.compile(rb'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>', re.S)

_http = SpotifyCatalog()  # its request rules only: never its tokens, searches or on/off setting


def fetch(playlist_id):
    """The page's body (bytes). Raises for anything but a 2xx answer."""
    if not TRACK_ID.fullmatch(playlist_id):
        raise ValueError("not a Spotify playlist id")
    try:
        return _http._request("GET", URL.format(playlist_id), limit=PAGE_MAX)
    finally:
        _http._session.cookies.clear()


def _image(entity):
    for src in (entity.get("coverArt") or {}).get("sources") or []:
        url = src.get("url") if isinstance(src, dict) else None
        if isinstance(url, str) and (ART_IMAGE.fullmatch(url) or CHART_IMAGE.fullmatch(url)):
            return url
    return None


def _song(row):
    """{id, title, artists, duration, explicit} of one row, None when it isn't a song (an episode, a local file)."""
    if not isinstance(row, dict) or row.get("entityType", "track") != "track":
        return None
    uri, title = row.get("uri"), row.get("title")
    tid = uri.removeprefix("spotify:track:") if isinstance(uri, str) and uri.startswith("spotify:track:") else ""
    # The credits are joined with ",\xa0"; a comma inside a name ("Tyler, The Creator") has a plain space.
    artists = [" ".join(a.split()) for a in str(row.get("subtitle") or "").split(",\xa0")]
    artists = [a[:200] for a in artists if a]
    if not TRACK_ID.fullmatch(tid) or not isinstance(title, str) or not title.strip() or not artists:
        return None
    ms = row.get("duration")
    ok = isinstance(ms, (int, float)) and not isinstance(ms, bool) and 0 < ms < 86_400_000
    return {"id": tid, "title": " ".join(title.split())[:200], "artists": artists[:10],
            "duration": round(ms / 1000) if ok else None, "explicit": row.get("isExplicit") is True}


def parse(body, playlist_id):
    """{title, image, tracks} of the playlist `playlist_id` in an embed page, in Spotify's order. Raises ValueError
    for a page of something else, or one without songs."""
    m = _DATA.search(body)
    try:
        entity = json.loads(m.group(1))["props"]["pageProps"]["state"]["data"]["entity"] if m else None
    except (ValueError, KeyError, TypeError):
        entity = None
    if not isinstance(entity, dict) or entity.get("type") != "playlist" or entity.get("id") != playlist_id:
        raise ValueError("Spotify's embed page has no such playlist")
    rows = entity.get("trackList")
    tracks = [t for t in map(_song, rows if isinstance(rows, list) else []) if t]
    if not tracks:
        raise ValueError("Spotify's embed page lists no songs")
    title = entity.get("title") or entity.get("name")
    return {"title": title.strip()[:200] if isinstance(title, str) else "", "image": _image(entity), "tracks": tracks}
