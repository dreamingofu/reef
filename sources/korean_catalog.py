"""Shared plumbing for the Korean catalog sources (Bugs, Melon, Genie): public web pages, metadata only.

These three services are catalogs here, not audio sources: search and a song's title/artist/album/art come from
their public HTML pages (no account, cookie or token), and playback is handed to the shared catalog matcher
(`sources.catalog_matching.resolve_catalog`), which finds the song on an enabled YouTube / Monochrome source and keeps
the catalog id; the stream hooks (usable / failed / forget) go to the same helper. A Korean 1-minute preview is
never returned as audio.

Requests are bounded: https to the provider's own hosts only (redirects are followed by hand and re-checked), a
connect/read timeout, a body cap, one retry for a dropped connection or a 5xx, and a short pause after the provider
refuses us (403 / 429) so a blocked service doesn't take a request per search. Logs name the provider, the error
kind and the URL path: never the query string (it holds the user's search). Parsed pages are cached in bounded TTL
caches; no lock is held over HTTP, and a request still in flight when clear() runs publishes nothing (no cached page,
no refusal pause). Nothing is fetched, and nothing cached is served, while the source's settings flag is off or absent.

The page parsers port the parser contracts of the Mornye extensions bugs-music / melon-music / genie-music 2.0.2
(github.com/mornyeapp/Mornye-Extension, Apache License 2.0); no extension code runs here.
"""
import html
import importlib
import json
import logging
import re
import threading
import time
from urllib.parse import urljoin, urlsplit

import requests

import settings

from .base import BROWSER_UA, Source

logger = logging.getLogger(__name__)

TIMEOUT = (4, 8)            # connect, read (seconds)
BODY_MAX = 3 * 1024 * 1024  # the biggest real page is ~200 KB
RETRIES = 1                 # after a dropped connection / timeout / 5xx; never after a 4xx
RETRY_WAIT = 0.5
MAX_REDIRECTS = 3
REFUSED_PAUSE = 30          # seconds without requests after a 403 / 429
QUERY_MAX = 200
TRACK_TTL = 6 * 3600
TRACK_MAX = 1000
SEARCH_TTL = 300
SEARCH_MAX = 64
_NATIVE_ID = re.compile(r"[0-9]{1,12}")  # fullmatch: ASCII digits only, no trailing newline
_clock = time.monotonic  # tests patch this


class CatalogError(Exception):
    """The provider couldn't answer. `kind`: off | invalid-id | network | http | refused | rate-limited | missing |
    too-large | not-html | unrecognized | mismatch | matching-unavailable."""

    def __init__(self, kind, message):
        super().__init__(message)
        self.kind = kind


class TTLCache:
    """A small thread-safe dict whose entries expire; when full, the oldest entry goes."""

    def __init__(self, ttl, max_entries):
        self.ttl, self.max = ttl, max_entries
        self._data = {}
        self._lock = threading.Lock()

    def get(self, key):
        with self._lock:
            hit = self._data.get(key)
            if hit is None:
                return None
            if hit[0] <= _clock():
                del self._data[key]
                return None
            return hit[1]

    def put(self, key, value):
        with self._lock:
            if key not in self._data and len(self._data) >= self.max:
                now = _clock()
                for k in [k for k, (expires, _) in self._data.items() if expires <= now]:
                    del self._data[k]
                if len(self._data) >= self.max:
                    del self._data[min(self._data, key=lambda k: self._data[k][0])]
            self._data[key] = (_clock() + self.ttl, value)

    def clear(self):
        with self._lock:
            self._data.clear()


# --- text helpers -----------------------------------------------------------------------------------------------

_COMMENT = re.compile(r"<!--[\s\S]*?-->")
_SCRIPT = re.compile(r"<(script|style)\b[^>]*>[\s\S]*?</\1>", re.I)
_BLOCK = re.compile(r"</?(?:br|p|div|li|ul|ol|dl|dt|dd|td|th|tr|table|h[1-6]|header|section)\b[^>]*>", re.I)
_TAG = re.compile(r"<[^>]*>")
_SPACE = re.compile(r"\s+")


def text(fragment, hidden=()):
    """The visible text of an HTML fragment: comments, scripts and leaf <span>/<em>/<strong> elements with one of
    the `hidden` classes (screen-reader labels, badges) dropped, block tags turned into spaces and inline ones removed
    ("<a>가</a>, <a>나</a>" is "가, 나"), entities decoded, spaces collapsed."""
    if not fragment:
        return ""
    s = _SCRIPT.sub(" ", _COMMENT.sub(" ", str(fragment)))
    if hidden:
        names = "|".join(re.escape(h) for h in hidden)
        s = re.sub(r"<(span|em|strong)\b[^>]*class=[\"'][^\"']*\b(?:%s)\b[^\"']*[\"'][^>]*>[^<]*</\1>" % names,
                   "", s, flags=re.I)
    s = html.unescape(_TAG.sub("", _BLOCK.sub(" ", s))).replace("\u00a0", " ")
    return _SPACE.sub(" ", s).strip()


def first(fragment, patterns, hidden=()):
    """text() of group 1 of the first pattern that matches with a non-empty result, else ""."""
    for rx in patterns:
        m = rx.search(fragment or "")
        if m and m.group(1):
            value = text(m.group(1), hidden)
            if value:
                return value
    return ""


def attr(value):
    """An attribute value with its entities decoded (`&amp;` in URLs)."""
    return html.unescape(value or "").strip()


def meta(page, prop):
    m = re.search(r"<meta\b[^>]*property=[\"']%s[\"'][^>]*content=[\"']([^\"']*)[\"']" % re.escape(prop), page, re.I)
    return attr(m.group(1)) if m else ""


def element(page, tag, cls, start=0):
    """The inner HTML of the first <tag class="... cls ..."> (nesting of the same tag counted), else ""."""
    open_rx = re.compile(r"<%s\b[^>]*class=[\"'][^\"']*\b%s\b[^\"']*[\"'][^>]*>" % (tag, re.escape(cls)), re.I)
    m = open_rx.search(page or "", start)
    if not m:
        return ""
    depth, pos = 1, m.end()
    for t in re.finditer(r"</?%s\b[^>]*>" % tag, page[pos:], re.I):
        depth += -1 if t.group(0).startswith("</") else 1
        if depth == 0:
            return page[pos:pos + t.start()]
    return ""


def structured(page, kind):
    """The first JSON-LD object of @type `kind` on the page (inside a list or an @graph too), else {}."""
    for m in re.finditer(r"<script\b[^>]*type=[\"']application/ld\+json[\"'][^>]*>([\s\S]*?)</script>", page, re.I):
        try:
            data = json.loads(m.group(1))
        except ValueError:
            continue
        stack = [data]
        while stack:
            value = stack.pop(0)
            if isinstance(value, list):
                stack.extend(value)
            elif isinstance(value, dict):
                types = value.get("@type")
                if types == kind or (isinstance(types, list) and kind in types):
                    return value
                if "@graph" in value:
                    stack.append(value["@graph"])
    return {}


def ld_text(value):
    """A JSON-LD string field as plain text (entities decoded); "" for anything else."""
    return text(value) if isinstance(value, str) else ""


def ld_names(value):
    """Names from a JSON-LD person/group or a list of them, joined with ", "."""
    if isinstance(value, list):
        return ", ".join(n for n in (ld_names(v) for v in value) if n)
    if isinstance(value, dict):
        return ld_text(value.get("name"))
    return ld_text(value)


def ld_urls(*values):
    """Every string among JSON-LD url / @id / sameAs values (each a string or a list of strings)."""
    out = []
    for v in values:
        for item in v if isinstance(v, list) else [v]:
            if isinstance(item, str) and item:
                out.append(item)
    return out


def seconds(value):
    """Duration in whole seconds from "PT3M53S", "3:53" or "1:02:03"; None when it isn't one."""
    value = (value or "").strip()
    m = re.fullmatch(r"PT(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?", value, re.I)
    if m and any(m.groups()):
        total = sum(float(g or 0) * mul for g, mul in zip(m.groups(), (3600, 60, 1)))
        return round(total) or None
    m = re.fullmatch(r"(?:(\d{1,2}):)?(\d{1,3}):([0-5]\d)", value)
    if m:
        return (int(m.group(1) or 0) * 3600 + int(m.group(2)) * 60 + int(m.group(3))) or None
    return None


_ISRC = re.compile(r"\b([A-Z]{2}[A-Z0-9]{3}\d{7})\b")


def isrc(value):
    m = _ISRC.search((value or "").upper())
    return m.group(1) if m else ""


def _on_hosts(url, hosts):
    """https to one of `hosts` with no port and no user info (not even an empty one); False for a malformed URL."""
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError:
        return False
    return parts.scheme == "https" and parts.hostname in hosts and port is None and "@" not in parts.netloc


def join_unique(names):
    out = []
    for n in names:
        if n and n not in out:
            out.append(n)
    return ", ".join(out)


# --- the source -------------------------------------------------------------------------------------------------

class KoreanCatalog(Source):
    """One public catalog. Subclasses set key/name/flag/HOSTS/ART_HOSTS and implement the page parsers."""
    can_keep = False  # until the root proves keeping a matched catalog track end to end
    catalog_only = True  # plays through a match (catalog_matching), never this service's audio
    codec_label = ""
    flag = ""         # the settings key that turns the source on (bool, default off)
    HOSTS = ()        # page hosts requests may go to
    ART_HOSTS = ()    # image CDN hosts artwork URLs may point at

    def __init__(self):
        self._session = requests.Session()
        self._session.headers.update({
            "User-Agent": BROWSER_UA,
            "Accept": "text/html,application/xhtml+xml",
            "Accept-Language": "ko-KR,ko;q=0.9,en;q=0.5",
        })
        self._tracks = TTLCache(TRACK_TTL, TRACK_MAX)     # native id -> {"detail": bool, title, artist, ...}
        self._searches = TTLCache(SEARCH_TTL, SEARCH_MAX)  # (query, ) -> [track dicts]
        self._refused_until = 0.0
        self._lock = threading.Lock()  # guards _epoch and every publication into the caches; never held over HTTP
        self._epoch = 0                # bumped by clear(): results fetched before it are not published

    # Subclasses: search_url(q) -> url; parse_search(page) -> [summary] or None (unrecognized page);
    # detail_url(native_id) -> url; parse_detail(page, native_id) -> summary (raises CatalogError).
    # A summary is {"id", "title", "artist", "album", "duration", "art", "isrc", "explicit"} (missing = "" / None).

    def enabled(self):
        return self.flag in settings.SCHEMA and bool(settings.get(self.flag))

    def clear(self):
        """Forget every cached page and a refusal pause (what a restart does). Requests already in flight still answer
        their callers but publish nothing."""
        with self._lock:
            self._epoch += 1
            self._refused_until = 0.0
            self._searches.clear()
            self._tracks.clear()

    def native(self, native_id):
        value = str(native_id or "")
        if not _NATIVE_ID.fullmatch(value):
            raise CatalogError("invalid-id", f"{self.name}: not a {self.name} song id")
        return value

    def _gate(self, native_id):
        """The checked native id; raises CatalogError while the source is off, before any cache is read."""
        native_id = self.native(native_id)
        if not self.enabled():
            raise CatalogError("off", f"{self.name} is turned off")
        return native_id

    # --- HTTP -----------------------------------------------------------------------------------------------

    def _fail(self, kind, message, url):
        try:
            path = urlsplit(url).path
        except ValueError:  # a malformed URL (a bad bracket) is still reported, by kind
            path = "?"
        logger.warning(f"{self.key} {kind}: {message} path={path}")
        raise CatalogError(kind, f"{self.name}: {message}")

    def _allowed(self, url):
        """https to one of HOSTS with no port and no user info (not even an empty one); a malformed URL is not."""
        return _on_hosts(url, self.HOSTS)

    def fetch(self, url):
        """The page at `url` as text. Raises CatalogError; never fetches while off or paused after a refusal."""
        if not self.enabled():
            raise CatalogError("off", f"{self.name} is turned off")
        if _clock() < self._refused_until:
            raise CatalogError("rate-limited", f"{self.name} refused recent requests; try again later")
        epoch = self._epoch
        for _ in range(MAX_REDIRECTS + 1):
            if not self._allowed(url):
                self._fail("refused", "redirected away from its public pages (sign-in or blocked)", url)
            r = self._get(url)
            if r.status_code in (301, 302, 303, 307, 308):
                location = r.headers.get("Location") or ""
                r.close()
                try:
                    url = urljoin(url, location)
                except ValueError:  # a malformed Location: refused like any other hop off the public pages
                    self._fail("refused", "redirected to a malformed address", url)
                continue
            try:
                return self._body(r, url, epoch)
            finally:
                r.close()
        self._fail("http", "too many redirects", url)

    def _get(self, url):
        for attempt in range(RETRIES + 1):
            try:
                r = self._session.get(url, timeout=TIMEOUT, stream=True, allow_redirects=False)
            except requests.RequestException as e:
                if attempt < RETRIES:
                    time.sleep(RETRY_WAIT)
                    continue
                kind = "timed out" if isinstance(e, requests.Timeout) else "connection failed"
                self._fail("network", f"network error ({kind}: {type(e).__name__})", url)
            if r.status_code >= 500 and attempt < RETRIES:
                r.close()
                time.sleep(RETRY_WAIT)
                continue
            return r

    def _pause(self, epoch):
        with self._lock:
            if epoch == self._epoch:  # a refusal answered to a request from before clear() doesn't pause
                self._refused_until = _clock() + REFUSED_PAUSE

    def _body(self, r, url, epoch):
        status = r.status_code
        if status in (401, 403):
            self._pause(epoch)
            self._fail("refused", f"blocked the request (HTTP {status})", url)
        if status == 429:
            self._pause(epoch)
            self._fail("rate-limited", "HTTP 429 too many requests", url)
        if status in (404, 410):
            self._fail("missing", f"page does not exist (HTTP {status})", url)
        if status != 200:
            self._fail("http", f"answered HTTP {status}", url)
        ctype = (r.headers.get("Content-Type") or "").lower()
        if "html" not in ctype:
            self._fail("not-html", f"answered {ctype.split(';')[0] or 'no content type'}, not a page", url)
        length = r.headers.get("Content-Length")
        if length and length.isdigit() and int(length) > BODY_MAX:
            self._fail("too-large", "page is too large", url)
        data = bytearray()
        for chunk in r.iter_content(64 * 1024):
            data += chunk
            if len(data) > BODY_MAX:
                self._fail("too-large", "page is too large", url)
        return bytes(data).decode(r.encoding or "utf-8", errors="replace")

    # --- Source interface -----------------------------------------------------------------------------------

    def art_url(self, url):
        """`url` as an https URL on one of the provider's image CDNs, else "" (never an arbitrary host)."""
        url = attr(url)
        if url.startswith("//"):
            url = "https:" + url
        if url.startswith("http://"):
            url = "https://" + url[len("http://"):]
        if len(url) > 1024 or not _on_hosts(url, self.ART_HOSTS):
            return ""
        return self.normalize_art(url.split("#")[0].split("?")[0])

    def normalize_art(self, url):
        return url

    def _track_dict(self, s):
        out = {
            "id": self.track_id(s["id"]),
            "title": s["title"],
            "channel": s.get("artist") or "",
            "duration": s.get("duration"),
            "thumb": s.get("art") or "",
            "art": s.get("art") or "",
            "source": self.key,
        }
        if s.get("album"):
            out["album"] = s["album"]
        if s.get("isrc"):
            out["isrc"] = s["isrc"]
        if s.get("explicit") is not None:
            out["explicit"] = bool(s["explicit"])
        return out

    def _remember(self, s, detail):
        """Merge a summary into the song cache. Caller holds self._lock, so a search row and a song page for the
        same id can't interleave their read and write."""
        known = self._tracks.get(s["id"]) or {}
        if known.get("detail") and not detail:
            return  # a search row never replaces the full song page
        # The song page wins; what only the search row had (an explicit flag, a duration) stays.
        fresh = {k: v for k, v in s.items() if v not in ("", None)}
        self._tracks.put(s["id"], {**known, **fresh, "detail": detail})

    def search(self, q, limit=10):
        q = " ".join(str(q or "").split())[:QUERY_MAX]
        if not q:
            return []
        limit = max(1, min(int(limit or 10), 50))
        if not self.enabled():
            raise CatalogError("off", f"{self.name} is turned off")
        rows = self._searches.get(q.lower())
        if rows is None:
            epoch = self._epoch
            page = self.fetch(self.search_url(q))
            parsed = self.parse_search(page)
            if parsed is None:
                self._fail("unrecognized", "search page was not a result list (blocked, sign-in or changed page)",
                           self.search_url(q))
            rows, found = [], {}
            for s in parsed:
                if s["id"] in found or not isinstance(s["id"], str) or not _NATIVE_ID.fullmatch(s["id"]) \
                        or not s.get("title"):
                    continue
                found[s["id"]] = s
                rows.append(self._track_dict(s))
            with self._lock:
                if epoch == self._epoch:
                    for s in found.values():
                        self._remember(s, detail=False)
                    self._searches.put(q.lower(), rows)
        return [dict(t) for t in rows[:limit]]

    def detail(self, native_id):
        """The full song page's summary (cached), fetched by id: works cold, after a restart."""
        native_id = self._gate(native_id)
        known = self._tracks.get(native_id)
        if known and known.get("detail"):
            return known
        epoch = self._epoch
        s = self.parse_detail(self.fetch(self.detail_url(native_id)), native_id)
        with self._lock:
            if epoch == self._epoch:
                self._remember(s, detail=True)
                return self._tracks.get(native_id) or {**s, "detail": True}
        return {**s, "detail": True}  # fetched before clear(): the caller's answer only, never cached

    def info(self, native_id, hint=None):
        """{title, artist, album, duration, art, isrc} from the song page. Raises CatalogError when the page can't
        be read and nothing was seen in a search either (a guess from `hint` is never returned as the song)."""
        try:
            s = self.detail(native_id)
        except CatalogError as e:
            if e.kind in ("off", "invalid-id", "mismatch", "missing"):
                raise
            s = self._tracks.get(self.native(native_id))
            if not s:
                raise
        return {"title": s.get("title") or None, "artist": s.get("artist") or None, "album": s.get("album") or None,
                "duration": s.get("duration"), "art": s.get("art") or None, "isrc": s.get("isrc") or None}

    def art(self, native_id, size):
        try:
            native_id = self._gate(native_id)
            known = self._tracks.get(native_id)
            url = known.get("art") if known else ""
            if not url:
                url = self.detail(native_id).get("art")
        except CatalogError:
            return None
        url = self.sized_art(url, size) if url else ""
        return ("redirect", url) if url else None

    def sized_art(self, url, size):
        return url

    def resolve(self, native_id, turn=None):
        """Audio comes from the shared catalog matcher (an enabled YouTube / Monochrome match), never this service."""
        native_id = self._gate(native_id)
        try:
            from .catalog_matching import resolve_catalog
        except ImportError:
            raise CatalogError("matching-unavailable",
                               f"{self.name} is a catalog: playing it needs catalog matching, which isn't installed")
        return resolve_catalog(self, native_id, turn)

    def _matching(self, hook, native_id):
        """(catalog matching's `hook`, checked id), or (None, None) while off, for a bad id, or when the helper (or
        that hook) isn't installed: the stream hooks then fail closed and the next resolve() says why."""
        try:
            native_id = self._gate(native_id)
            return getattr(importlib.import_module(".catalog_matching", __package__), hook), native_id
        except (CatalogError, ImportError, AttributeError):
            return None, None

    def usable(self, native_id, entry):
        hook, native_id = self._matching("usable", native_id)
        return bool(hook(self, native_id, entry)) if hook else False

    def failed(self, native_id, entry, verdict):
        hook, native_id = self._matching("failed", native_id)
        if hook:
            hook(self, native_id, entry, verdict)

    def forget(self, native_id):
        hook, native_id = self._matching("forget", native_id)
        if hook:
            hook(self, native_id)

    def describe(self):
        return {**super().describe(), "catalog_only": True, "playback": "matched"}
