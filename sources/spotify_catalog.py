"""Spotify's public web catalog (open.spotify.com, as an anonymous web player): song search, one song's tags and
cover art. Catalog only: Spotify's audio is never streamed; `resolve` plays the same song from YouTube or
Monochrome (sources/catalog_matching.py), and the track keeps its "sp:<id>" id.

Ported to Python from the spotify-web metadata extension 1.10.2 (https://github.com/zarzet/spotify-web, packaged
for Mornye, Apache-2.0; see docs/sources/spotify_catalog.md), only what Reef's Source interface needs:

- an anonymous session like the web player's: GET open.spotify.com (the `sp_t` device cookie, the client version),
  GET /api/token with a TOTP from the web player's published secret (an access token), POST clienttoken (a client
  token). No account, cookie or token of the owner's is read; nothing is persisted.
- the GraphQL `searchDesktop` (songs) and `getTrack` persisted queries on api-partner.spotify.com, and the
  web player's track metadata (JSON) on spclient for the ISRC, asked only when one song's tags are wanted.

Every request: https to the hosts below only, on the default port and with no user info (redirects too: each hop
is checked before it is asked, at most MAX_REDIRECTS), (connect, read) timeouts, a body cap, at most ATTEMPTS tries
for timeouts / 408 / 425 / 429 / 5xx, and one token refresh on a 401. Logs carry host + path, never a query, a token
or a body. Off (the `spotify_web` setting absent or false) means no request at all and nothing cached served.

A song is only ever kept under the id Spotify's answer names (its `id` and `uri` must agree), and an answer asked
before `clear` is never cached after it.

`artwork` (GET /api/artwork/spotify, spotify_artwork_api.py) finds one track's / album's / artist's art by name:
one searchDesktop (or one getTrack for a known track id), a conservative match, bounded caches. See
docs/sources/spotify_artwork.md.
"""
import base64
import hashlib
import hmac
import json
import logging
import re
import threading
import time
import unicodedata
from urllib.parse import urljoin, urlsplit

import requests

import settings
from ytmusic import _TTLCache

from .base import BROWSER_UA, Source
from .catalog_matching import SourceUnavailable, failed, forget, resolve_catalog, usable

logger = logging.getLogger(__name__)

FLAG = "spotify_web"
HOSTS = ("open.spotify.com", "clienttoken.spotify.com", "api-partner.spotify.com", "spclient.wg.spotify.com")
ART_HOSTS = ("i.scdn.co",)
TRACK_ID = re.compile(r"[0-9A-Za-z]{22}")  # fullmatch: ASCII only, no trailing newline
TIMEOUT = (4, 10)          # (connect, read) seconds per attempt
DEADLINE = 25              # seconds for one call, retries included
ATTEMPTS = 3
BODY_MAX = 4 << 20         # bytes; the home page is ~0.5 MB, a search ~0.2 MB
RETRY_STATUS = {408, 425, 429, 500, 502, 503, 504}
REDIRECT_STATUS = {301, 302, 303, 307, 308}
MAX_REDIRECTS = 5
SEARCH_MAX = 25
META_TTL, META_MAX = 6 * 3600, 2000
SEARCH_TTL = 60
MISS_TTL = 60              # a song Spotify says doesn't exist, asked again after this

# The web player's TOTP secret (version 61) as spotify-web 1.10.2 carries it; Spotify rotates these.
TOTP_VERSION = 61
TOTP_SECRET = (44, 55, 47, 42, 70, 40, 34, 114, 76, 74, 50, 111, 120, 97, 75, 76, 94, 102, 43, 69, 49, 120, 118, 80,
               64, 78)
SEARCH_HASH = "fcad5a3e0d5af727fb76966f06971c19cfa2275e6ff7671196753e008611873c"
TRACK_HASH = "612585ae06ba435ad26369870deaae23b5c8800a256cd8a57e08eddc25a37294"
QUERY_URL = "https://api-partner.spotify.com/pathfinder/v2/query"
METADATA_URL = "https://spclient.wg.spotify.com/metadata/4/track/{}?market=from_token"  # JSON; carries the ISRC
BASE62 = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
ISRC = re.compile(r"[A-Z]{2}[A-Z0-9]{3}[0-9]{7}")  # fullmatch, on ASCII text only
EXPIRY_SKEW = 60           # seconds a token is given up before it expires
_APP_CONFIG = re.compile(r'<script id="appServerConfig" type="text/plain">([^<]+)</script>')
# Cover sizes are one path segment of i.scdn.co/image/<code><hash>: 300 px, 640 px and the largest (~2000 px).
COVER_300, COVER_640, COVER_MAX = "ab67616d00001e02", "ab67616d0000b273", "ab67616d000082c1"
_COVER = re.compile(COVER_300 + "|" + COVER_640 + "|" + COVER_MAX)

# Artwork lookups (docs/sources/spotify_artwork.md).
ARTWORK_KINDS = ("track", "album", "artist")
ART_IMAGE = re.compile(r"https://i\.scdn\.co/image/[0-9a-f]{40}")  # fullmatch: the only image_url ever answered
ARTWORK_LIMIT = 10         # items asked of the one search
ARTWORK_TTL, ARTWORK_MISS_TTL, ARTWORK_MAX = 6 * 3600, 600, 512
ARTWORK_SLOTS = 2          # artwork lookups asking Spotify at once; one more answers busy (nothing is queued)
ARTWORK_FOLLOWERS = 8      # requests waiting on one lookup already asked; one more answers busy
ARTWORK_WAIT = DEADLINE + 5  # seconds such a request waits for that answer
DURATION_SLACK = 3         # seconds a requested duration may differ from Spotify's
SAME_SLACK = 1             # seconds two of Spotify's copies of one recording may differ
_ALBUM_CODE = "ab67616d"   # i.scdn.co image code of album covers: never answered as an artist's portrait
_DISPLAY = re.compile(r"\s*(?:[(\[]\s*official\s+(?:music\s+)?(?:audio|video)\s*[)\]]"
                      r"|\s-\s+official\s+(?:music\s+)?(?:audio|video))$")  # on _norm text
_TOPIC = re.compile(r"\s+-\s+topic$")
_SPLIT = re.compile(r"\s*(?:,|&|;|\sfeat\.\s|\sft\.\s)\s*")


def _totp(now=None):
    """The 6-digit TOTP /api/token wants: RFC 6238 over the secret's digits (each byte XOR its position)."""
    key = "".join(str(b ^ ((i % 33) + 9)) for i, b in enumerate(TOTP_SECRET)).encode("ascii")
    counter = int((time.time() if now is None else now) // 30)
    digest = hmac.new(key, counter.to_bytes(8, "big"), hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    code = int.from_bytes(digest[offset:offset + 4], "big") & 0x7FFFFFFF
    return f"{code % 1000000:06d}"


def _allowed(url, hosts):
    """https to one of `hosts` on the default port, with no user info (not even an empty one)."""
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError:
        return False
    return parts.scheme == "https" and parts.hostname in hosts and "@" not in parts.netloc and port in (None, 443)


def _path(url):
    """Host + path of `url` for logs (no query: it can carry a search or a TOTP)."""
    parts = urlsplit(url)
    return f"{parts.hostname}{parts.path}"


def _get(data, *path):
    for p in path:
        if isinstance(p, int):
            data = data[p] if isinstance(data, list) and len(data) > p else None
        else:
            data = data.get(p) if isinstance(data, dict) else None
        if data is None:
            return None
    return data


def _id_of(item):
    """The 22-character id an item names by `id` and/or a "spotify:track:<id>" `uri`: "" when it names none, a
    malformed one, or two different ones."""
    if not isinstance(item, dict):
        return ""
    named = []
    if item.get("id") is not None:
        named.append(item["id"])
    if item.get("uri") is not None:
        uri = item["uri"]
        named.append(uri[len("spotify:track:"):] if isinstance(uri, str) and uri.startswith("spotify:track:") else "")
    first = named[0] if named else ""
    return first if isinstance(first, str) and TRACK_ID.fullmatch(first) and all(x == first for x in named) else ""


def _artists(items):
    out, seen = [], set()
    for item in items if isinstance(items, list) else []:
        data = item.get("data") or item if isinstance(item, dict) else {}
        if not isinstance(data, dict):
            continue
        name = str(_get(data, "profile", "name") or data.get("name") or "").strip()
        if name and name.lower() not in seen:
            seen.add(name.lower())
            out.append(name)
    return out


def _cover(album):
    """The largest cover of an album's `coverArt` as its largest-size URL ("" when none is on i.scdn.co)."""
    best, best_size = "", -1
    for src in _get(album, "coverArt", "sources") or []:
        url = src.get("url") if isinstance(src, dict) else None
        if not isinstance(url, str) or not _allowed(url, ART_HOSTS):
            continue
        w, h = src.get("width") or 0, src.get("height") or 0
        size = w * h if isinstance(w, int) and isinstance(h, int) else 0
        if size > best_size:
            best, best_size = url, size
    return _COVER.sub(COVER_MAX, best, count=1) if best else ""


def sized(url, size):
    """`url` (any cover size) at the size closest above `size` px."""
    code = COVER_300 if size <= 300 else COVER_640 if size <= 640 else COVER_MAX
    return _COVER.sub(code, url, count=1) if url else ""


def gid(native_id):
    """The 32-hex-digit id spclient wants for a base-62 track id."""
    n = 0
    for ch in native_id:
        n = n * 62 + BASE62.index(ch)
    return f"{n:032x}"


def _meta(data):
    """{id, title, artists, album, duration, art, explicit} of a Track object, else None."""
    if not isinstance(data, dict):
        return None
    tid = _id_of(data)
    title = str(data.get("name") or "").strip()
    if not tid or not title:
        return None
    artists = _artists(_get(data, "artists", "items")) \
        or _artists((_get(data, "firstArtist", "items") or []) + (_get(data, "otherArtists", "items") or []))
    album = data.get("albumOfTrack") if isinstance(data.get("albumOfTrack"), dict) else {}
    ms = _get(data, "duration", "totalMilliseconds") or _get(data, "trackDuration", "totalMilliseconds")
    rating = _get(data, "contentRating", "label")
    return {"id": tid, "title": title, "artists": ", ".join(artists), "album": str(album.get("name") or "").strip(),
            "duration": round(ms / 1000) if isinstance(ms, (int, float)) and not isinstance(ms, bool) and ms > 0
            else None, "art": _cover(album), "explicit": isinstance(rating, str) and rating.upper() == "EXPLICIT",
            "isrc": None}  # None = not asked yet; search results don't carry it


class ArtworkBusy(SourceUnavailable):
    """ARTWORK_SLOTS lookups are already asking Spotify (or too many wait on one): ask again shortly."""


def _norm(text):
    """Text as compared: NFKC, case-folded, whitespace collapsed (accents and punctuation kept)."""
    return " ".join(unicodedata.normalize("NFKC", str(text or "")).casefold().split())


def _title_key(text):
    """A title as compared: _norm less one trailing "(Official Audio)" / "[Official Music Video]" / "- Official
    Video" (display only). feat. / with groups, Live, Remix, Remaster, Edit and Version stay: they name the recording."""
    return _DISPLAY.sub("", _norm(text))


def _artist_key(text):
    """An artist as compared: _norm less a trailing " - Topic" (YouTube's auto-generated channel names)."""
    return _TOPIC.sub("", _norm(text))


def _artist_match(wanted, names):
    """Whether `wanted` (one artist, or several joined by , & ; feat. ft.) credits Spotify's `names` (in order): the
    whole credit, its first artist, or exactly the same set of artists."""
    w, keys = _artist_key(wanted), [_artist_key(n) for n in names]
    if not w or not keys:
        return False
    if w == keys[0] or w == ", ".join(keys):
        return True
    parts = {p for p in _SPLIT.split(w) if p}
    return len(parts) > 1 and parts == set(keys)


def _kind_id(item, kind):
    """Like _id_of for a Spotify `kind` ("track", "album", "artist"): the 22-character id an item names by `id`
    and/or a "spotify:<kind>:<id>" `uri`, "" when it names none, a malformed one, or two different ones."""
    if not isinstance(item, dict):
        return ""
    prefix, named = f"spotify:{kind}:", []
    if item.get("id") is not None:
        named.append(item["id"])
    if item.get("uri") is not None:
        uri = item["uri"]
        named.append(uri[len(prefix):] if isinstance(uri, str) and uri.startswith(prefix) else "")
    first = named[0] if named else ""
    return first if isinstance(first, str) and TRACK_ID.fullmatch(first) and all(x == first for x in named) else ""


def _art_url(url):
    """`url` when it is exactly https://i.scdn.co/image/<40 hex> (no port, user info, query or fragment), else ""."""
    return url if isinstance(url, str) and ART_IMAGE.fullmatch(url) else ""


def _portrait(artist):
    """The largest image of an artist's own avatar ("" when none is a plain i.scdn.co image or it's an album cover)."""
    best, best_size = "", -1
    for src in _get(artist, "visuals", "avatarImage", "sources") or []:
        url = _art_url(src.get("url") if isinstance(src, dict) else None)
        if not url or url.rsplit("/", 1)[1].startswith(_ALBUM_CODE):
            continue
        w, h = src.get("width") or 0, src.get("height") or 0
        size = w * h if isinstance(w, int) and isinstance(h, int) else 0
        if size > best_size:
            best, best_size = url, size
    return best


def _items(value):
    return value if isinstance(value, list) else []


def _track_candidate(data):
    """{id, title, artists, album, duration, explicit, image} of a Track object ("image" "" when it has none), else
    None."""
    if not isinstance(data, dict) or data.get("__typename", "Track") != "Track":
        return None
    tid, title = _kind_id(data, "track"), str(data.get("name") or "").strip()
    names = _artists(_get(data, "artists", "items")) \
        or _artists(_items(_get(data, "firstArtist", "items")) + _items(_get(data, "otherArtists", "items")))
    if not tid or not title or not names:
        return None
    album = data.get("albumOfTrack") if isinstance(data.get("albumOfTrack"), dict) else {}
    ms = _get(data, "duration", "totalMilliseconds") or _get(data, "trackDuration", "totalMilliseconds")
    rating = _get(data, "contentRating", "label")
    return {"id": tid, "title": title, "artists": names, "album": str(album.get("name") or "").strip(),
            "duration": round(ms / 1000) if isinstance(ms, (int, float)) and not isinstance(ms, bool) and ms > 0
            else None, "explicit": isinstance(rating, str) and rating.upper() == "EXPLICIT",
            "image": _art_url(_cover(album))}


def _album_candidate(data):
    if not isinstance(data, dict) or data.get("__typename", "Album") != "Album":
        return None
    aid, title = _kind_id(data, "album"), str(data.get("name") or "").strip()
    names = _artists(_get(data, "artists", "items"))
    if not aid or not title or not names:
        return None
    return {"id": aid, "title": title, "artists": names, "image": _art_url(_cover(data))}


def _artist_candidate(data):
    if not isinstance(data, dict) or data.get("__typename", "Artist") != "Artist":
        return None
    aid = _kind_id(data, "artist")
    name = str(_get(data, "profile", "name") or data.get("name") or "").strip()
    if not aid or not name:
        return None
    return {"id": aid, "title": name, "artists": [name], "image": _portrait(data)}


def _candidates(data, kind):
    """The candidates of one `kind` in a searchDesktop answer, in Spotify's order."""
    root = _get(data, "data", "searchV2")
    if not isinstance(root, dict):
        raise SourceUnavailable("Spotify's search answer changed shape")
    out = []
    if kind == "track":
        for item in _items(_get(root, "tracksV2", "items") or _get(root, "tracks", "items")):
            out.append(_track_candidate(_get(item, "item", "data") or _get(item, "track") or _get(item, "data")))
    else:
        parse = _album_candidate if kind == "album" else _artist_candidate
        path = ("albumsV2", "albums") if kind == "album" else ("artists",)
        items = next((x for x in (_get(root, p, "items") for p in path) if x), None)
        for item in _items(items):
            out.append(parse(_get(item, "item", "data") or _get(item, "data") or item))
    return [c for c in out if c]


def _same(kind, a, b):
    """Whether two candidates are one recording / release / artist (Spotify lists some twice)."""
    if a["id"] == b["id"]:
        return True
    if kind == "artist" or a["image"] != b["image"] or _title_key(a["title"]) != _title_key(b["title"]) \
            or [_artist_key(n) for n in a["artists"]] != [_artist_key(n) for n in b["artists"]]:
        return False
    if kind == "album":
        return True
    return _title_key(a["album"]) == _title_key(b["album"]) and a["explicit"] == b["explicit"] \
        and a["duration"] is not None and b["duration"] is not None and abs(a["duration"] - b["duration"]) <= SAME_SLACK


def _pick(cands, kind, title, artist, album, duration, sid):
    """The one candidate the request names, None when none does or several different ones do."""
    keep = []
    for c in cands:
        if sid and c["id"] != sid:
            continue
        if kind == "artist":
            ok = _artist_key(c["title"]) == _artist_key(title)
        else:
            ok = _title_key(c["title"]) == _title_key(title) and _artist_match(artist, c["artists"])
        if ok and kind == "track" and album is not None:
            ok = _title_key(c["album"]) == _title_key(album)
        if ok and kind == "track" and duration is not None:
            ok = c["duration"] is not None and abs(c["duration"] - duration) <= DURATION_SLACK
        if ok:
            keep.append(c)
    if not keep or not all(_same(kind, keep[0], c) for c in keep[1:]):
        return None
    return keep[0]


class _Flight:
    """One artwork lookup on its way: the requests asking the same thing wait for its answer."""

    def __init__(self):
        self.done = threading.Event()
        self.waiting = 0
        self.found = None
        self.error = None


class SpotifyCatalog(Source):
    key = "sp"
    name = "Spotify"
    can_keep = False       # keeping goes through the matched source; not proven until integration
    codec_label = ""
    catalog_only = True    # plays through a match (catalog_matching), never Spotify audio

    def __init__(self):
        self._session = requests.Session()
        self._lock = threading.Lock()
        self._auth = {}    # access, access_exp, client, client_exp, client_id, device, version (monotonic expiries)
        self._epoch = 0    # bumped by clear: what was asked before it is not kept after it
        self._tracks = _TTLCache(META_TTL, META_MAX)   # native id -> meta
        self._misses = _TTLCache(MISS_TTL, 512)        # native id -> True: Spotify said there's no such song
        self._searches = _TTLCache(SEARCH_TTL, 128)
        self._artworks = _TTLCache(ARTWORK_TTL, ARTWORK_MAX)            # artwork key -> answer
        self._artwork_misses = _TTLCache(ARTWORK_MISS_TTL, ARTWORK_MAX)  # artwork key -> True: no confident match
        self._flights = {}                                              # (epoch, artwork key) -> _Flight
        self._art_slots = threading.BoundedSemaphore(ARTWORK_SLOTS)

    def enabled(self):
        return FLAG in settings.SCHEMA and bool(settings.get(FLAG))

    def _require(self):
        if not self.enabled():
            raise SourceUnavailable("Spotify is off")

    # ---------- HTTP ----------

    def _request(self, method, url, headers=None, body=None, limit=None, deadline=None):
        """The response body (bytes) of a 2xx answer. Raises requests.HTTPError (with .response) for any other."""
        if not _allowed(url, HOSTS):
            raise ValueError(f"refusing a request to {urlsplit(url).hostname!r}")
        limit = limit or BODY_MAX
        deadline = deadline or time.monotonic() + DEADLINE
        last = None
        for attempt in range(ATTEMPTS):
            if time.monotonic() >= deadline:
                break
            try:
                r = self._send(method, url, {"User-Agent": BROWSER_UA, **(headers or {})}, body)
            except (requests.ConnectionError, requests.Timeout) as e:
                last = e
                logger.warning(f"spotify {method} {_path(url)} attempt={attempt + 1}: {type(e).__name__}")
                self._pause(attempt, None, deadline)
                continue
            try:
                if not all(_allowed(x.url, HOSTS) for x in (*r.history, r)):
                    raise ValueError("Spotify redirected off its hosts")
                if r.status_code in RETRY_STATUS and attempt < ATTEMPTS - 1:
                    logger.warning(f"spotify {method} {_path(url)} attempt={attempt + 1}: HTTP {r.status_code}")
                    self._pause(attempt, r.headers.get("Retry-After"), deadline)
                    continue
                if not 200 <= r.status_code < 300:
                    raise requests.HTTPError(f"Spotify answered HTTP {r.status_code}", response=r)
                return self._read(r, limit)
            finally:
                r.close()
        if last is not None:
            raise last
        raise requests.Timeout("Spotify didn't answer in time")

    def _send(self, method, url, headers, body):
        """The answer to `method url`, following redirects by hand: each hop is checked before it is asked, with
        requests' own rules (303 / 302 / POST 301 become a body-less GET; credentials stay on their host)."""
        for _ in range(MAX_REDIRECTS + 1):
            r = self._session.request(method, url, headers=headers, data=body, timeout=TIMEOUT, stream=True,
                                      allow_redirects=False)
            location = r.headers.get("Location") if r.status_code in REDIRECT_STATUS else None
            if not location:
                return r
            r.close()
            hop = urljoin(url, location)
            if not _allowed(hop, HOSTS):
                raise ValueError("Spotify redirected off its hosts")
            if r.status_code not in (307, 308):
                if method != "HEAD" and r.status_code in (302, 303) or method == "POST" and r.status_code == 301:
                    method = "GET"
                body = None
                headers = {k: v for k, v in headers.items()
                           if k.lower() not in ("content-type", "content-length", "transfer-encoding")}
            if urlsplit(hop).hostname != urlsplit(url).hostname:
                headers = {k: v for k, v in headers.items() if k.lower() not in ("authorization", "client-token")}
            url = hop
        raise ValueError("Spotify redirected too many times")

    @staticmethod
    def _read(r, limit):
        size = r.headers.get("Content-Length")
        if size and size.isdigit() and int(size) > limit:
            raise ValueError("Spotify's answer is too large")
        out = bytearray()
        for chunk in r.iter_content(65536):
            out += chunk
            if len(out) > limit:
                raise ValueError("Spotify's answer is too large")
        return bytes(out)

    @staticmethod
    def _pause(attempt, retry_after, deadline):
        wait = min(0.25 * 2 ** attempt, 2.0)
        if retry_after and str(retry_after).isdigit():
            wait = max(wait, min(int(retry_after), 5))
        time.sleep(max(0.0, min(wait, deadline - time.monotonic())))

    @staticmethod
    def _json(raw):
        try:
            data = json.loads(raw)
        except ValueError:
            raise ValueError("Spotify's answer isn't JSON") from None
        if not isinstance(data, dict):
            raise ValueError("Spotify's answer isn't a JSON object")
        return data

    # ---------- anonymous session ----------

    def _session_info(self):
        r_body = self._request("GET", "https://open.spotify.com/")
        device = next((c.value for c in self._session.cookies if c.name == "sp_t" and c.value), None)
        version = None
        m = _APP_CONFIG.search(r_body.decode("utf-8", "replace"))
        if m:
            try:
                version = json.loads(base64.b64decode(m.group(1))).get("clientVersion")
            except (ValueError, AttributeError):
                version = None
        return device, version

    def _tokens(self, refresh=False):
        """(access token, client token, client version), fetching what's missing or about to expire."""
        now = time.monotonic()
        with self._lock:
            a, epoch = dict(self._auth), self._epoch
        if refresh:
            a = {k: v for k, v in a.items() if k in ("device", "version")}
        if not a.get("device") or not a.get("version"):
            a["device"], a["version"] = self._session_info()
            if not a["device"] or not isinstance(a["version"], str):
                raise SourceUnavailable("Spotify's web player page changed (no device cookie / client version)")
        if not a.get("access") or a.get("access_exp", 0) <= now:
            code = _totp()
            raw = self._request("GET", "https://open.spotify.com/api/token?reason=init&productType=web-player"
                                f"&totp={code}&totpVer={TOTP_VERSION}&totpServer={code}")
            data = self._json(raw)
            token, exp_ms = data.get("accessToken"), data.get("accessTokenExpirationTimestampMs")
            if not isinstance(token, str) or not token or data.get("isAnonymous") is False:
                raise SourceUnavailable("Spotify gave no anonymous web-player token")
            ttl = (exp_ms / 1000 - time.time()) if isinstance(exp_ms, (int, float)) else 1800
            a.update(access=token, access_exp=now + max(0, ttl - EXPIRY_SKEW), client_id=data.get("clientId"))
        if not a.get("client") or a.get("client_exp", 0) <= now:
            if not isinstance(a.get("client_id"), str) or not a["client_id"]:
                raise SourceUnavailable("Spotify gave no client id")
            payload = {"client_data": {"client_version": a["version"], "client_id": a["client_id"], "js_sdk_data": {
                "device_brand": "unknown", "device_model": "unknown", "os": "windows", "os_version": "NT 10.0",
                "device_id": a["device"], "device_type": "computer"}}}
            data = self._json(self._request("POST", "https://clienttoken.spotify.com/v1/clienttoken",
                                            {"Content-Type": "application/json", "Accept": "application/json"},
                                            json.dumps(payload)))
            token = _get(data, "granted_token", "token")
            ttl = _get(data, "granted_token", "expires_after_seconds")
            if data.get("response_type") != "RESPONSE_GRANTED_TOKEN_RESPONSE" or not isinstance(token, str):
                raise SourceUnavailable("Spotify refused a client token")
            a.update(client=token, client_exp=now + max(0, (ttl if isinstance(ttl, int) else 1800) - EXPIRY_SKEW))
        with self._lock:
            if epoch == self._epoch:
                self._auth = a
        return a["access"], a["client"], a["version"]

    def _query(self, operation, variables, sha):
        payload = json.dumps({"variables": variables, "operationName": operation,
                              "extensions": {"persistedQuery": {"version": 1, "sha256Hash": sha}}})
        for refresh in (False, True):
            access, client, version = self._tokens(refresh)
            try:
                raw = self._request("POST", QUERY_URL, {"Authorization": f"Bearer {access}", "Client-Token": client,
                                                        "Spotify-App-Version": version,
                                                        "Content-Type": "application/json"}, payload)
            except requests.HTTPError as e:
                if getattr(e.response, "status_code", None) == 401:
                    if not refresh:
                        continue  # a token Spotify stopped taking: fetch new ones once
                    raise SourceUnavailable("Spotify keeps refusing its own token") from e
                raise
            data = self._json(raw)
            if data.get("errors") and not data.get("data"):
                raise SourceUnavailable(f"Spotify's {operation} query failed")
            return data
        raise SourceUnavailable("Spotify keeps refusing its own token")

    # ---------- catalog ----------

    def _keep(self, cache, key, value, epoch):
        """Cache `value` unless `clear` ran since `epoch` was read."""
        with self._lock:
            if epoch == self._epoch:
                cache.put(key, value)

    def _track(self, data, epoch):
        meta = _meta(data)
        if meta is None:
            return None
        self._keep(self._tracks, meta["id"], meta, epoch)
        return {"id": self.track_id(meta["id"]), "title": meta["title"], "channel": meta["artists"],
                "duration": meta["duration"], "thumb": sized(meta["art"], 300), "art": sized(meta["art"], 640),
                "source": self.key, "album": meta["album"], "isrc": "", "explicit": meta["explicit"]}

    def search(self, q, limit=10):
        self._require()
        q = " ".join(str(q or "").split())[:200]
        limit = max(1, min(int(limit or 10), SEARCH_MAX))
        if not q:
            return []
        epoch = self._epoch
        hit = self._searches.get((q.lower(), limit))
        if hit is not None:
            return [dict(t) for t in hit]
        data = self._query("searchDesktop", {
            "searchTerm": q, "offset": 0, "limit": limit, "numberOfTopResults": 5, "includeAudiobooks": False,
            "includeArtistHasConcertsField": False, "includePreReleases": False, "includeAuthors": False},
            SEARCH_HASH)
        items = _get(data, "data", "searchV2", "tracksV2", "items") or _get(data, "data", "searchV2", "tracks", "items")
        if not isinstance(items, list):
            if not isinstance(_get(data, "data", "searchV2"), dict):
                raise SourceUnavailable("Spotify's search answer changed shape")
            items = []
        out, seen = [], set()
        for item in items:
            data_ = _get(item, "item", "data") or _get(item, "track") or _get(item, "data")
            t = self._track(data_, epoch)
            if t and t["id"] not in seen:
                seen.add(t["id"])
                out.append(t)
            if len(out) >= limit:
                break
        self._keep(self._searches, (q.lower(), limit), [dict(t) for t in out], epoch)
        return out

    def lookup(self, native_id):
        """The song's meta {id, title, artists, album, duration, art, explicit}, None when Spotify has no such
        song. Raises when Spotify is off (nothing cached is served then), can't be asked, or answers with another
        song."""
        self._require()
        if not TRACK_ID.fullmatch(str(native_id or "")):
            return None
        epoch = self._epoch
        hit = self._tracks.get(native_id)
        if hit is not None:
            return dict(hit)
        if self._misses.get(native_id):
            return None
        data = self._query("getTrack", {"uri": f"spotify:track:{native_id}"}, TRACK_HASH)
        union = _get(data, "data", "trackUnion")
        if not isinstance(union, dict):
            raise SourceUnavailable("Spotify's track answer changed shape")
        meta = None
        if union.get("__typename", "Track") == "Track":
            if _id_of(union) != native_id:
                raise SourceUnavailable("Spotify answered with another song")  # never kept as this id's tags
            meta = _meta(union)
        if meta is None:
            self._keep(self._misses, native_id, True, epoch)
            return None
        self._keep(self._tracks, native_id, meta, epoch)
        return dict(meta)

    def _isrc(self, native_id):
        """The song's ISRC from spclient ("" when it has none or can't be asked: the tags don't need it)."""
        try:
            access, client, _ = self._tokens()
            data = self._json(self._request("GET", METADATA_URL.format(gid(native_id)), {
                "Authorization": f"Bearer {access}", "Client-Token": client, "Accept": "application/json"}))
        except Exception as e:
            logger.warning(f"spotify isrc id={native_id}: {type(e).__name__}")
            return ""
        for x in data.get("external_id") or []:
            value = x.get("id") if isinstance(x, dict) and x.get("type") == "isrc" else None
            if isinstance(value, str) and value.isascii() and ISRC.fullmatch(value.upper()):
                return value.upper()
        return ""

    def info(self, native_id, hint=None):
        if not self.enabled():
            return {}
        epoch = self._epoch
        try:
            meta = self.lookup(native_id)
        except Exception as e:
            logger.warning(f"spotify info id={native_id}: {type(e).__name__}")
            return {}
        if not meta:
            return {}
        if meta.get("isrc") is None and self.enabled():
            meta["isrc"] = self._isrc(native_id)
            self._keep(self._tracks, native_id, dict(meta), epoch)
        return {"title": meta["title"], "artist": meta["artists"], "album": meta["album"],
                "duration": meta["duration"], "art": meta["art"] or None, "isrc": meta.get("isrc") or None}

    def art(self, native_id, size):
        if not self.enabled():
            return None
        try:
            url = (self.lookup(native_id) or {}).get("art")
        except Exception as e:
            logger.warning(f"spotify art id={native_id}: {type(e).__name__}")
            return None
        return ("redirect", sized(url, size)) if url and _allowed(url, ART_HOSTS) else None

    def resolve(self, native_id, turn=None):
        self._require()
        if not TRACK_ID.fullmatch(str(native_id or "")):
            raise SourceUnavailable("Not a Spotify song id")
        return resolve_catalog(self, native_id, turn)

    def _hooked(self, native_id):
        """Whether the stream hooks may hand `native_id` on: never while off or for a non-canonical id (usable is
        then False and failed / forget do nothing; the next resolve says why)."""
        return self.enabled() and isinstance(native_id, str) and bool(TRACK_ID.fullmatch(native_id))

    def usable(self, native_id, entry):
        return bool(usable(self, native_id, entry)) if self._hooked(native_id) else False

    def failed(self, native_id, entry, verdict):
        if self._hooked(native_id):
            failed(self, native_id, entry, verdict)

    def forget(self, native_id):
        if self._hooked(native_id):
            forget(self, native_id)

    def describe(self):
        return {**super().describe(), "catalog_only": True, "playback": "matched"}

    # ---------- artwork ----------

    def artwork(self, kind, title, artist="", album=None, duration=None, sid=None):
        """{provider, kind, id, title, artist, image_url, spotify_url} of the one track / album / artist the request
        names, None when Spotify has no confident match. `album` and `duration` (seconds) only narrow tracks; an
        artist is named by `title`. `sid` is a known Spotify id of `kind`. Raises SourceUnavailable when off (nothing
        cached is served), when Spotify can't be asked, or when `clear` ran / it was turned off while asking;
        ArtworkBusy when ARTWORK_SLOTS lookups are already out. Arguments are validated by spotify_artwork_api.py."""
        self._require()
        key = (kind, _title_key(title), "" if kind == "artist" else _artist_key(artist),
               _title_key(album) if kind == "track" and album is not None else None,
               duration if kind == "track" else None, sid or None)
        with self._lock:
            epoch = self._epoch
            hit = self._artworks.get(key)
            if hit is not None:
                return dict(hit)
            if self._artwork_misses.get(key):
                return None
            flight = self._flights.get((epoch, key))
            leader = flight is None
            if leader:
                if not self._art_slots.acquire(blocking=False):
                    raise ArtworkBusy("Too many artwork lookups at once")
                flight = self._flights[(epoch, key)] = _Flight()
            elif flight.waiting >= ARTWORK_FOLLOWERS:
                raise ArtworkBusy("Too many requests wait on this artwork")
            else:
                flight.waiting += 1
        if leader:
            try:
                flight.found = self._artwork_fetch(kind, title, artist, album, duration, sid)
            except Exception as e:
                flight.error = e if isinstance(e, SourceUnavailable) else SourceUnavailable("Spotify can't be asked")
                logger.warning(f"spotify artwork kind={kind}: {type(e).__name__}")
            finally:
                on = self.enabled()
                with self._lock:
                    fresh = on and epoch == self._epoch
                    if self._flights.get((epoch, key)) is flight:
                        del self._flights[(epoch, key)]
                    if fresh and flight.error is None:
                        if flight.found is None:
                            self._artwork_misses.put(key, True)
                        else:
                            self._artworks.put(key, dict(flight.found))
                if not fresh and flight.error is None:
                    flight.error = SourceUnavailable("Spotify was cleared or turned off while asked")
                self._art_slots.release()
                flight.done.set()
        else:
            try:
                answered = flight.done.wait(ARTWORK_WAIT)
            finally:
                with self._lock:
                    flight.waiting -= 1
            if not answered:
                raise SourceUnavailable("Spotify didn't answer in time")
        if flight.error is not None:
            raise flight.error if leader else SourceUnavailable(str(flight.error))
        on = self.enabled()
        with self._lock:
            if not on or epoch != self._epoch:
                raise SourceUnavailable("Spotify was cleared or turned off while asked")
        return dict(flight.found) if flight.found is not None else None

    def _artwork_fetch(self, kind, title, artist, album, duration, sid):
        """One getTrack (a known track id) or one searchDesktop, matched; None for no confident match."""
        if kind == "track" and sid:
            union = _get(self._query("getTrack", {"uri": f"spotify:track:{sid}"}, TRACK_HASH), "data", "trackUnion")
            if not isinstance(union, dict):
                raise SourceUnavailable("Spotify's track answer changed shape")
            if union.get("__typename", "Track") != "Track":
                return None
            if _kind_id(union, "track") != sid:
                raise SourceUnavailable("Spotify answered with another song")
            cands = [c for c in (_track_candidate(union),) if c]
        else:
            term = title if kind == "artist" else f"{title} {artist}"
            cands = _candidates(self._query("searchDesktop", {
                "searchTerm": " ".join(term.split())[:200], "offset": 0, "limit": ARTWORK_LIMIT,
                "numberOfTopResults": 5, "includeAudiobooks": False, "includeArtistHasConcertsField": False,
                "includePreReleases": False, "includeAuthors": False}, SEARCH_HASH), kind)
        c = _pick(cands, kind, title, artist, album, duration, sid)
        if c is None or not c["image"] or not TRACK_ID.fullmatch(c["id"]):
            return None
        return {"provider": "spotify", "kind": kind, "id": c["id"], "title": c["title"][:200],
                "artist": ", ".join(c["artists"])[:200], "image_url": c["image"],
                "spotify_url": f"https://open.spotify.com/{kind}/{c['id']}"}

    def clear(self):
        """Forget tokens, cached songs and artwork (tests, or after Spotify changed its web player); answers still on
        their way are not kept, and artwork lookups still on their way answer unavailable."""
        with self._lock:
            self._epoch += 1
            self._auth = {}
            self._tracks.clear()
            self._misses.clear()
            self._searches.clear()
            self._artworks.clear()
            self._artwork_misses.clear()
            self._flights.clear()


SOURCE = SpotifyCatalog()
