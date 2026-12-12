"""Apple Music's public catalog (amp-api.music.apple.com, as music.apple.com's own web page asks it): song search,
one song's tags (with the ISRC) and cover art. Catalog only: Apple's audio is never streamed; `resolve` plays the
same song from YouTube or Monochrome (sources/catalog_matching.py), and the track keeps its "ap:<id>" id.

Ported to Python from the apple-music metadata extension 1.4.14 (https://github.com/zarzet/SpotiFLAC-Mobile,
packaged for Mornye, Apache-2.0; see docs/sources/apple_catalog.md), only what Reef's Source interface needs:

- the public developer token music.apple.com embeds for its own web player (a JWT in the page, else in its main
  JS bundle), kept until shortly before its `exp`. No Media User Token, account or subscription: no lyrics, no
  library, no audio.
- GET /v1/catalog/<storefront>/search?types=songs and /songs/<id>.

Every request: https to the hosts below only, on the default port and with no user info (redirects too: each hop
is checked before it is asked, at most MAX_REDIRECTS), (connect, read) timeouts, a body cap (a larger one for the JS
bundle), at most ATTEMPTS tries for timeouts / 408 / 425 / 429 / 5xx, and one token refresh on a 401. Logs carry
host + path, never a query, a token or a body. Off (the `apple_music` setting absent or false) means no request at
all and nothing cached served. An answer asked before `clear` is never cached after it.
"""
import base64
import json
import logging
import re
import threading
import time
from urllib.parse import quote, urlencode, urljoin, urlsplit

import requests

import settings
from ytmusic import _TTLCache

from .base import BROWSER_UA, Source
from .catalog_matching import SourceUnavailable, failed, forget, resolve_catalog, usable

logger = logging.getLogger(__name__)

FLAG = "apple_music"
STOREFRONT = "us"
HOSTS = ("music.apple.com", "amp-api.music.apple.com")
TRACK_ID = re.compile(r"[0-9]{1,20}")  # fullmatch: ASCII digits only, no trailing newline
TIMEOUT = (4, 10)          # (connect, read) seconds per attempt
DEADLINE = 25              # seconds for one call, retries included
ATTEMPTS = 3
BODY_MAX = 4 << 20         # bytes: the page and API answers
BUNDLE_MAX = 16 << 20      # the web player's main JS bundle (~5 MB) when the page doesn't carry the token
BUNDLES_TRIED = 3
RETRY_STATUS = {408, 425, 429, 500, 502, 503, 504}
REDIRECT_STATUS = {301, 302, 303, 307, 308}
MAX_REDIRECTS = 5
SEARCH_MAX = 25
META_TTL, META_MAX = 6 * 3600, 2000
SEARCH_TTL = 60
MISS_TTL = 60
TOKEN_SKEW = 300           # seconds a token is given up before its exp
TOKEN_DEFAULT_TTL = 12 * 3600
ART_MIN, ART_MAX = 60, 3000
API = "https://amp-api.music.apple.com/v1/catalog/"
PAGE = "https://music.apple.com/us/browse"
# The web player's token: an ES256 JWT with kid WebPlayKid (Apple has used both header field orders).
_JWT = re.compile(r"(?:eyJhbGciOiJFUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6IldlYlBsYXlLaWQifQ"
                  r"|eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiIsImtpZCI6IldlYlBsYXlLaWQifQ)\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")
_DEV_TOKEN = re.compile(r"devToken=(" + _JWT.pattern + ")")
_BUNDLE = re.compile(r'src="(/assets/index[^"]*\.js)"')
ISRC = re.compile(r"[A-Z]{2}[A-Z0-9]{3}[0-9]{7}")  # fullmatch, on ASCII text only


def _allowed(url, hosts):
    """https to one of `hosts` on the default port, with no user info (not even an empty one)."""
    return _plain_https(url, lambda host: host in hosts)


def _art_host(host):
    return isinstance(host, str) and (host == "mzstatic.com" or host.endswith(".mzstatic.com"))


def _art_ok(url):
    """An artwork URL on Apple's mzstatic CDN, held to the same rules as a request (`_allowed`)."""
    return _plain_https(url, _art_host)


def _plain_https(url, host_ok):
    """https to a host `host_ok` takes, on the default port, with no user info; False for a malformed URL."""
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError:
        return False
    return parts.scheme == "https" and host_ok(parts.hostname) and "@" not in parts.netloc and port in (None, 443)


def _path(url):
    """Host + path of `url` for logs (no query: it can carry a search)."""
    parts = urlsplit(url)
    return f"{parts.hostname}{parts.path}"


def _token_exp(token):
    """Seconds since the epoch at which the JWT `token` expires (None when it doesn't say)."""
    try:
        body = token.split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
    except (ValueError, IndexError):
        return None
    exp = claims.get("exp") if isinstance(claims, dict) else None
    return exp if isinstance(exp, (int, float)) and not isinstance(exp, bool) else None


def sized(template, size):
    """An artwork URL template ("…/{w}x{h}bb.jpg") at `size` px (square)."""
    if not template:
        return ""
    px = str(max(ART_MIN, min(int(size or 600), ART_MAX)))
    return template.replace("{w}", px).replace("{h}", px).replace("{f}", "jpg").replace("{c}", "bb")


def _meta(song):
    """{id, title, artists, album, duration, art (template), isrc, explicit} of a songs resource, else None."""
    if not isinstance(song, dict) or song.get("type", "songs") != "songs":
        return None
    sid, a = str(song.get("id") or ""), song.get("attributes")
    if not TRACK_ID.fullmatch(sid) or not isinstance(a, dict):
        return None
    title = str(a.get("name") or "").strip()
    if not title:
        return None
    ms = a.get("durationInMillis")
    template = (a.get("artwork") or {}).get("url") if isinstance(a.get("artwork"), dict) else None
    isrc = str(a.get("isrc") or "")
    isrc = isrc.upper() if isrc.isascii() else ""
    return {"id": sid, "title": title, "artists": str(a.get("artistName") or "").strip(),
            "album": str(a.get("albumName") or "").strip(),
            "duration": round(ms / 1000) if isinstance(ms, (int, float)) and not isinstance(ms, bool) and ms > 0
            else None, "art": template if isinstance(template, str) and _art_ok(template) else "",
            "isrc": isrc if ISRC.fullmatch(isrc) else "", "explicit": a.get("contentRating") == "explicit"}


class AppleCatalog(Source):
    key = "ap"
    name = "Apple Music"
    can_keep = False       # keeping goes through the matched source; not proven until integration
    codec_label = ""
    catalog_only = True    # plays through a match (catalog_matching), never Apple audio

    def __init__(self, storefront=STOREFRONT):
        self.storefront = storefront
        self._session = requests.Session()
        self._lock = threading.Lock()
        self._token = (None, 0.0)  # (developer token, monotonic time it's given up)
        self._epoch = 0            # bumped by clear: what was asked before it is not kept after it
        self._tracks = _TTLCache(META_TTL, META_MAX)
        self._misses = _TTLCache(MISS_TTL, 512)
        self._searches = _TTLCache(SEARCH_TTL, 128)

    def enabled(self):
        return FLAG in settings.SCHEMA and bool(settings.get(FLAG))

    def _require(self):
        if not self.enabled():
            raise SourceUnavailable("Apple Music is off")

    # ---------- HTTP ----------

    def _request(self, url, headers=None, limit=None, deadline=None):
        """The body (bytes) of a 2xx answer to GET `url`. Raises requests.HTTPError (with .response) otherwise."""
        if not _allowed(url, HOSTS):
            raise ValueError(f"refusing a request to {urlsplit(url).hostname!r}")
        limit = limit or BODY_MAX
        deadline = deadline or time.monotonic() + DEADLINE
        last = None
        for attempt in range(ATTEMPTS):
            if time.monotonic() >= deadline:
                break
            try:
                r = self._send(url, {"User-Agent": BROWSER_UA, **(headers or {})})
            except (requests.ConnectionError, requests.Timeout) as e:
                last = e
                logger.warning(f"apple GET {_path(url)} attempt={attempt + 1}: {type(e).__name__}")
                self._pause(attempt, None, deadline)
                continue
            try:
                if not all(_allowed(x.url, HOSTS) for x in (*r.history, r)):
                    raise ValueError("Apple redirected off its hosts")
                if r.status_code in RETRY_STATUS and attempt < ATTEMPTS - 1:
                    logger.warning(f"apple GET {_path(url)} attempt={attempt + 1}: HTTP {r.status_code}")
                    self._pause(attempt, r.headers.get("Retry-After"), deadline)
                    continue
                if not 200 <= r.status_code < 300:
                    raise requests.HTTPError(f"Apple Music answered HTTP {r.status_code}", response=r)
                return self._read(r, limit)
            finally:
                r.close()
        if last is not None:
            raise last
        raise requests.Timeout("Apple Music didn't answer in time")

    def _send(self, url, headers):
        """The answer to GET `url`, following redirects by hand: each hop is checked before it is asked; the
        token stays on its host (requests' own rule)."""
        for _ in range(MAX_REDIRECTS + 1):
            r = self._session.get(url, headers=headers, timeout=TIMEOUT, stream=True, allow_redirects=False)
            location = r.headers.get("Location") if r.status_code in REDIRECT_STATUS else None
            if not location:
                return r
            r.close()
            hop = urljoin(url, location)
            if not _allowed(hop, HOSTS):
                raise ValueError("Apple redirected off its hosts")
            if urlsplit(hop).hostname != urlsplit(url).hostname:
                headers = {k: v for k, v in headers.items() if k.lower() != "authorization"}
            url = hop
        raise ValueError("Apple redirected too many times")

    @staticmethod
    def _read(r, limit):
        size = r.headers.get("Content-Length")
        if size and size.isdigit() and int(size) > limit:
            raise ValueError("Apple Music's answer is too large")
        out = bytearray()
        for chunk in r.iter_content(65536):
            out += chunk
            if len(out) > limit:
                raise ValueError("Apple Music's answer is too large")
        return bytes(out)

    @staticmethod
    def _pause(attempt, retry_after, deadline):
        wait = min(0.25 * 2 ** attempt, 2.0)
        if retry_after and str(retry_after).isdigit():
            wait = max(wait, min(int(retry_after), 5))
        time.sleep(max(0.0, min(wait, deadline - time.monotonic())))

    # ---------- developer token ----------

    def _fetch_token(self):
        page = self._request(PAGE).decode("utf-8", "replace")
        m = _DEV_TOKEN.search(page)
        token = m.group(1) if m else None
        if not token:
            m = _JWT.search(page)
            token = m.group(0) if m else None
        if not token:
            for path in [p for p in _BUNDLE.findall(page) if "-legacy" not in p][:BUNDLES_TRIED]:
                try:
                    bundle = self._request("https://music.apple.com" + path, limit=BUNDLE_MAX)
                except Exception as e:
                    logger.warning(f"apple token bundle: {type(e).__name__}")
                    continue
                m = _JWT.search(bundle.decode("utf-8", "replace"))
                if m:
                    token = m.group(0)
                    break
        if not token:
            raise SourceUnavailable("Apple Music's web page changed (no public developer token found)")
        exp = _token_exp(token)
        ttl = exp - time.time() if exp else TOKEN_DEFAULT_TTL
        if ttl <= TOKEN_SKEW:
            raise SourceUnavailable("Apple Music's public developer token is already expired")
        return token, time.monotonic() + ttl - TOKEN_SKEW

    def _developer_token(self, refresh=False):
        with self._lock:
            (token, until), epoch = self._token, self._epoch
        if refresh or not token or until <= time.monotonic():
            token, until = self._fetch_token()
            with self._lock:
                if epoch == self._epoch:
                    self._token = (token, until)
        return token

    def _api(self, path, params):
        url = API + quote(self.storefront, safe="") + "/" + path + ("?" + urlencode(params) if params else "")
        for refresh in (False, True):
            token = self._developer_token(refresh)
            try:
                raw = self._request(url, {"Authorization": f"Bearer {token}", "Origin": "https://music.apple.com",
                                          "Referer": "https://music.apple.com/"})
            except requests.HTTPError as e:
                if getattr(e.response, "status_code", None) == 401:
                    if not refresh:
                        continue  # a token Apple stopped taking: read the page again once
                    raise SourceUnavailable("Apple Music keeps refusing its own token") from e
                raise
            try:
                data = json.loads(raw)
            except ValueError:
                raise ValueError("Apple Music's answer isn't JSON") from None
            if not isinstance(data, dict):
                raise ValueError("Apple Music's answer isn't a JSON object")
            return data
        raise SourceUnavailable("Apple Music keeps refusing its own token")

    # ---------- catalog ----------

    def _keep(self, cache, key, value, epoch):
        """Cache `value` unless `clear` ran since `epoch` was read."""
        with self._lock:
            if epoch == self._epoch:
                cache.put(key, value)

    def _track(self, song, epoch):
        meta = _meta(song)
        if meta is None:
            return None
        self._keep(self._tracks, meta["id"], meta, epoch)
        return {"id": self.track_id(meta["id"]), "title": meta["title"], "channel": meta["artists"],
                "duration": meta["duration"], "thumb": sized(meta["art"], 300), "art": sized(meta["art"], 600),
                "source": self.key, "album": meta["album"], "isrc": meta["isrc"], "explicit": meta["explicit"]}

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
        data = self._api("search", {"term": q, "types": "songs", "limit": limit})
        results = data.get("results")
        if not isinstance(results, dict):
            raise SourceUnavailable("Apple Music's search answer changed shape")
        songs = (results.get("songs") or {}).get("data") if isinstance(results.get("songs"), dict) else []
        out, seen = [], set()
        for song in songs if isinstance(songs, list) else []:
            t = self._track(song, epoch)
            if t and t["id"] not in seen:
                seen.add(t["id"])
                out.append(t)
            if len(out) >= limit:
                break
        self._keep(self._searches, (q.lower(), limit), [dict(t) for t in out], epoch)
        return out

    def lookup(self, native_id):
        """The song's meta {id, title, artists, album, duration, art, isrc, explicit}, None when Apple has no such
        song. Raises when Apple Music is off (nothing cached is served then) or can't be asked."""
        self._require()
        if not TRACK_ID.fullmatch(str(native_id or "")):
            return None
        epoch = self._epoch
        hit = self._tracks.get(native_id)
        if hit is not None:
            return dict(hit)
        if self._misses.get(native_id):
            return None
        try:
            data = self._api("songs/" + native_id, None)
        except requests.HTTPError as e:
            if getattr(e.response, "status_code", None) == 404:
                self._keep(self._misses, native_id, True, epoch)
                return None
            raise
        songs = data.get("data")
        if not isinstance(songs, list):
            raise SourceUnavailable("Apple Music's song answer changed shape")
        meta = next((m for m in map(_meta, songs) if m and m["id"] == native_id), None)
        if meta is None:
            self._keep(self._misses, native_id, True, epoch)
            return None
        self._keep(self._tracks, native_id, meta, epoch)
        return dict(meta)

    def info(self, native_id, hint=None):
        if not self.enabled():
            return {}
        try:
            meta = self.lookup(native_id)
        except Exception as e:
            logger.warning(f"apple info id={native_id}: {type(e).__name__}")
            return {}
        if not meta:
            return {}
        return {"title": meta["title"], "artist": meta["artists"], "album": meta["album"],
                "duration": meta["duration"], "art": sized(meta["art"], 1000) or None, "isrc": meta["isrc"] or None}

    def art(self, native_id, size):
        if not self.enabled():
            return None
        try:
            template = (self.lookup(native_id) or {}).get("art")
        except Exception as e:
            logger.warning(f"apple art id={native_id}: {type(e).__name__}")
            return None
        return ("redirect", sized(template, size)) if template else None

    def resolve(self, native_id, turn=None):
        self._require()
        if not TRACK_ID.fullmatch(str(native_id or "")):
            raise SourceUnavailable("Not an Apple Music song id")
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

    def clear(self):
        """Forget the token and cached songs (tests, or after Apple changed its web page); answers still on their
        way are not kept."""
        with self._lock:
            self._epoch += 1
            self._token = (None, 0.0)
            self._tracks.clear()
            self._misses.clear()
            self._searches.clear()


SOURCE = AppleCatalog()
