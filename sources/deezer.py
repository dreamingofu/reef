"""Deezer (`dz`): song search and one song's tags and cover art from Deezer's public API (api.deezer.com), and the
song's own full-length FLAC through the signed api.zarz.moe/v2 gateway the deezer extension uses. The audio needs a
Connected signed session (sources/signed_session.py, scope "dz"): nothing here bootstraps one, so a missing session
raises ConnectionNeeded and the UI offers Connect. Off unless a `deezer` setting exists and is on (it doesn't yet:
the source is wired in by a later integration step), and not registered in sources.ALL.

Ported to Python from the deezer extension 1.3.7 (registry `deezer`; signed appVersion deezer@1.3.5;
docs/sources/deezer.md), only what Reef's Source interface needs. Its JavaScript was read as data, never run:

- metadata (deezerGet/formatTrack): GET https://api.deezer.com/search?q=<q>&limit=<n> ({data: [track]}) and
  /track/<id>. Title, artists (contributors, else artist), album, duration, ISRC, explicit and the album cover on
  *.dzcdn.net (raised to 1400x1400 as highestQualityDeezerCoverURL does). The 30 s `preview` is never read.
- audio (resolveDownloadDescriptor): a download ticket from POST /tickets {capability: "download_ticket", provider:
  "dzr", resource_hash: sha256("dzr:track:https://www.deezer.com/track/<id>")}, then POST /dl/dzr {id, type: "track",
  platform: "deezer", url} with that ticket in X-Zarz-Ticket. The descriptor's URL and encryption are read exactly
  as resolveDescriptorDownloadURL / descriptorRequiresClientDecryption / parseBoolean do, failing closed when its
  own fields disagree.

What plays: Deezer's FLAC, the whole song. An unencrypted descriptor is handed to the streamer as its CDN URL after a
bounded probe of its first bytes shows a FLAC STREAMINFO of the song's length. An encrypted one is downloaded whole
(sources/gateway_audio.py), decrypted on the server exactly as the extension's patternedFileTransform asks (Blowfish
CBC, key from generateBlowfishKeyHex, IV 0001020304050607 fresh for each transformed block, every third complete
2048-byte block from the first, a partial final block untouched) with the vetted Cryptodome cipher, checked to be
a FLAC file that decodes whole (local FFmpeg) and only then handed on as a file entry: its bytes are the plaintext,
unchanged. Never a preview, never another track, never encrypted bytes as audio.

Every URL taken from an answer is checked against Deezer's CDN (https, default port, no userinfo, each redirect hop
checked first; preview hosts refused); the gateway's signed headers never go to the CDN. Logs carry the song id and
a result code, never a URL, a ticket, a key or an answer body.
"""
import hashlib
import json
import logging
import math
import os
import re
import threading
import time
from http.cookiejar import DefaultCookiePolicy
from urllib.parse import quote, urlsplit

import requests

import config
import settings

from . import gateway_audio as audio
from .base import BROWSER_UA, Source
from .catalog_matching import SourceUnavailable

logger = logging.getLogger(__name__)

FLAG = "deezer"
PROVIDER = "dz"               # the signed-session scope (deezer@1.3.5, as the manifest's signedSession pins it)
TICKET_PROVIDER = "dzr"       # the provider word the extension's signedTicket() hashes and sends
DL_PATH = "/dl/dzr"
API = "https://api.deezer.com"
TRACK_URL = "https://www.deezer.com/track/{}"
BLOWFISH_SECRET = b"g4el58wc0zvf9na1"            # CONFIG.blowfishSecret (not the older jo6aey6haid2Teih9)
BLOWFISH_IV = bytes.fromhex("0001020304050607")  # CONFIG.blowfishIVHex
BLOCK = 2048                  # CONFIG.chunkSize; every third complete block (offset 0) is encrypted
COVER_SIZE = 1400             # CONFIG.coverMaxSize
TRACK_ID = re.compile(r"[1-9][0-9]{0,18}")   # fullmatch: ASCII digits, no leading zero, no trailing newline
ISRC = re.compile(r"[A-Z]{2}[A-Z0-9]{3}[0-9]{7}")
GATEWAY_DEADLINE = 30         # seconds for the gateway part of one resolve (tickets, /dl/dzr, retries)
MATERIALIZE_DEADLINE = 240    # seconds for downloading, decrypting and checking one song
META_TTL, SEARCH_TTL, META_MAX = 300, 60, 500  # metadataCacheTtlMs / metadataCacheMaxEntries
SEARCH_MAX, QUERY_MAX = 50, 200                # customSearch caps limit at 50
_TIMEOUT = (4, 10)
_DEADLINE_S = 20              # one metadata body
_API_MAX = 2 * 1024 * 1024
_JSON_DEPTH, _JSON_NODES = 12, 20_000
_PROBE_BYTES = 64 * 1024
_SLACK_S = 10                 # the most a file may differ from the song's catalog length
_MAX_SONG_S = 2 * 3600
_MAX_REDIRECTS = 3
_ATTEMPTS = 2                 # at most one more ticket/poll after a retryable gateway answer
_RETRY_SLEEP_MAX = 5
_READ = 2048 * 3 * 128        # decrypt buffer: a whole number of 3-block stripes
_DETERMINISTIC = re.compile(r"(TRACK_NOT_FOUND|TRACK_UNAVAILABLE|TRACK_NOT_AVAILABLE|QUALITY_UNAVAILABLE|"
                            r"QUALITY_NOT_AVAILABLE|CODEC_UNAVAILABLE)\Z")

_API_HOST = lambda host: host == "api.deezer.com"  # noqa: E731
_DZCDN = audio.host_rule("dzcdn.net")              # the manifest's *.dzcdn.net permission


def CDN_HOST(host):
    """Deezer's audio CDN: a proper subdomain of dzcdn.net, never a preview host (cdns-preview-*.dzcdn.net)."""
    return _DZCDN(host) and "preview" not in host


_ART_HOST = _DZCDN
_ART_PATH = re.compile(r"/images/(?:cover|artist)/[0-9a-f]{32}/[0-9]{2,4}x[0-9]{2,4}-[0-9]{6}-[0-9]{1,3}-[0-9]-[0-9]"
                       r"\.jpg\Z")
_COVER_SIZE = re.compile(r"/([0-9]+)x([0-9]+)-([0-9]+)-([0-9]+)-([0-9]+)-([0-9]+)\.jpg\Z")
_CDN_HEADERS = {"User-Agent": BROWSER_UA}
_API_HEADERS = {"User-Agent": BROWSER_UA, "Accept": "application/json"}


# ---------- errors (messages are fixed text plus public fields: safe to show) ----------

class DeezerError(SourceUnavailable):
    """Deezer can't give this song right now; `reason` says why (machine word)."""
    code = "source_unavailable"

    def __init__(self, message, reason="", status=0, retry_after=0, retry_mode=""):
        super().__init__(message)
        self.reason = reason or self.code
        self.status = status
        self.retry_after = retry_after
        self.retry_mode = retry_mode


class ConnectionNeeded(DeezerError):
    """No usable signed session (reason: helper_missing, not_connected, expired, invalid): the owner has to Connect."""
    code = "connection_required"


class VerificationNeeded(ConnectionNeeded):
    """The gateway wants this session verified again: Connect again."""
    code = "verification_required"


class StreamRefused(DeezerError):
    """What the gateway or the CDN gave isn't the song's full FLAC (reason: preview, descriptor, url, encrypted,
    not_flac, duration, size, other_id, ...)."""
    code = "stream_refused"


class DependencyMissing(DeezerError):
    """The server lacks something Deezer's encrypted audio needs (FFmpeg, or Cryptodome's Blowfish)."""
    code = "dependency_missing"


def _from_host(e):
    """The DeezerError for an error the signed-session host raised (matched by its typed `code`), or None."""
    code = getattr(e, "code", None)
    if not isinstance(code, str) or not hasattr(e, "provider"):
        return None
    reason = getattr(e, "reason", "") or ""
    if code == "verification_required":
        return VerificationNeeded("Deezer asks to verify the connection: Connect again", reason="verify")
    if code == "connection_required":
        return ConnectionNeeded("Deezer isn't connected: Connect first", reason=reason or "not_connected")
    if code in ("gateway_error", "provider_unavailable"):
        status = getattr(e, "status", 0) or 0
        gateway = getattr(e, "gateway_code", "") or ""
        what = "Deezer is unavailable right now" if code == "provider_unavailable" else "Deezer's gateway refused"
        err = DeezerError(f"{what}: HTTP {status}" + (f" {gateway}" if gateway else ""),
                          reason=gateway.lower() or ("rate_limited" if status == 429 else f"http_{status}"),
                          status=status, retry_after=_seconds(getattr(e, "retry_after", 0)),
                          retry_mode=getattr(e, "retry_mode", "") or "")
        err.gateway_code = gateway
        err.retryable = bool(getattr(e, "retryable", False))
        return err
    messages = {"cancelled": "Deezer request cancelled", "deadline_exceeded": "Deezer didn't answer in time",
                "superseded": "Deezer's connection was cleared during the request",
                "network_error": "Deezer's gateway is unreachable",
                "protocol_error": "Deezer's gateway answer is unreadable",
                "request_refused": "Reef refused the Deezer request",
                "unknown_provider": "Deezer has no signed-session scope",
                "store_error": "Deezer's connection record can't be read"}
    return DeezerError(messages.get(code, "Deezer's signed request failed"),
                       reason={"deadline_exceeded": "deadline"}.get(code, code))


def _from_audio(e):
    """The DeezerError for a gateway_audio error (its reason kept)."""
    if isinstance(e, audio.ToolMissing):
        return DependencyMissing(str(e), reason="ffmpeg_missing")
    if isinstance(e, audio.Superseded):
        return DeezerError("Deezer's song was dropped while it was being prepared", reason="superseded")
    if isinstance(e, audio.Cancelled):
        return DeezerError("Deezer request cancelled", reason="cancelled")
    if isinstance(e, audio.DeadlineExceeded):
        return DeezerError("Deezer's song took too long to prepare", reason="deadline")
    if isinstance(e, audio.Refused):
        return StreamRefused(f"Deezer's audio was refused: {e}", reason=e.reason)
    if isinstance(e, audio.FetchFailed):
        return DeezerError(f"Deezer's CDN failed: {e}", reason=e.reason)
    if isinstance(e, audio.ToolFailed):
        return StreamRefused("Deezer's audio doesn't decode as a whole FLAC file", reason="not_flac")
    return DeezerError(f"Deezer's song couldn't be prepared: {e}", reason=getattr(e, "reason", "") or "audio")


# ---------- numbers, text and JSON (fail closed: no bools, NaN, huge or negative values) ----------

def _num(value, lo=0.0, hi=1e12):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if isinstance(value, int) and not -10 ** 15 <= value <= 10 ** 15:
        return None
    value = float(value)
    return value if math.isfinite(value) and lo < value <= hi else None


def _seconds(value):
    n = _num(value, lo=-1, hi=86400)
    return n if n and n > 0 else 0


def _text(value, limit=500):
    return value.strip()[:limit] if isinstance(value, str) else ""


def _bounded(data):
    """True while `data` nests at most _JSON_DEPTH deep with at most _JSON_NODES values (checked without recursion)."""
    stack, count = [(data, 0)], 0
    while stack:
        value, depth = stack.pop()
        count += 1
        if count > _JSON_NODES or depth > _JSON_DEPTH:
            return False
        if isinstance(value, dict):
            stack.extend((v, depth + 1) for v in value.values())
        elif isinstance(value, list):
            stack.extend((v, depth + 1) for v in value)
    return True


def _loads(body):
    def constant(name):
        raise ValueError(name)
    try:
        data = json.loads(body, parse_constant=constant)
    except (ValueError, TypeError, RecursionError):  # also an over-long integer literal (int max str digits)
        return None
    return data if _bounded(data) else None


def is_track_id(value):
    return isinstance(value, str) and bool(TRACK_ID.fullmatch(value))


def _id_of(value):
    """A canonical Deezer id from an answer's `id` (int or digit string), else None."""
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        value = str(value) if 0 < value < 10 ** 19 else ""
    return value if is_track_id(value) else None


def track_url(track_id):
    return TRACK_URL.format(track_id)


def ticket_hash(track_id):
    """signedTicket's resource_hash: sha256 of "dzr:track:<the full track URL lower-cased>" (hex)."""
    return hashlib.sha256(f"{TICKET_PROVIDER}:track:{track_url(track_id).lower()}".encode()).hexdigest()


def blowfish_key(track_id):
    """generateBlowfishKeyHex: md5 hex (ASCII) of the id; key byte i = hex[i] ^ hex[i + 16] ^ secret[i]."""
    md5 = hashlib.md5(track_id.encode("ascii")).hexdigest().encode("ascii")
    return bytes(md5[i] ^ md5[i + 16] ^ BLOWFISH_SECRET[i] for i in range(16))


# ---------- metadata (formatTrack) ----------

def art_url(value):
    """highestQualityDeezerCoverURL for a cover on Deezer's image CDN (1400x1400 unless already larger), else ""."""
    url = audio.checked_url(value, _ART_HOST)
    if not url or "?" in url:
        return ""
    u = urlsplit(url)
    path = u.path
    m = _COVER_SIZE.search(path)
    if m and not (int(m.group(1)) >= COVER_SIZE and int(m.group(2)) >= COVER_SIZE):
        path = path[:m.start()] + f"/{COVER_SIZE}x{COVER_SIZE}-" + "-".join(m.groups()[2:]) + ".jpg"
    return f"https://{u.hostname}{path}" if _ART_PATH.fullmatch(path) else ""


def _artists(track):
    """normalizeArtists without the private gateway: main/featured contributors, else the track's artist."""
    names, seen = [], set()
    for c in track.get("contributors") if isinstance(track.get("contributors"), list) else []:
        if not isinstance(c, dict):
            continue
        role, name = _text(c.get("role"), 80).lower(), _text(c.get("name"), 200)
        if name and re.search(r"main|featured|artist|performer", role) and name.lower() not in seen:
            seen.add(name.lower())
            names.append(name)
    if not names and isinstance(track.get("artist"), dict):
        name = _text(track["artist"].get("name"), 200)
        names = [name] if name else []
    return ", ".join(names[:20])


def _truthy(value):
    """isTruthyMetadata."""
    if value is True or (isinstance(value, int) and not isinstance(value, bool) and value == 1):
        return True
    return isinstance(value, str) and value.strip().lower() in ("1", "true", "explicit")


def parse_track(item):
    """The fields Reef uses from one /track or /search item, or None when it isn't a full track. `preview` is never
    read."""
    if not isinstance(item, dict) or item.get("type", "track") != "track":
        return None
    track_id = _id_of(item.get("id"))
    title = _text(item.get("title")) or _text(item.get("title_short"))
    duration = _num(item.get("duration"), hi=86400)
    if not track_id or not title or not duration:
        return None
    album = item.get("album") if isinstance(item.get("album"), dict) else {}
    cover = next((art_url(album.get(k)) for k in ("cover_xl", "cover_big", "cover_medium", "cover")
                  if art_url(album.get(k))), "")
    isrc = _text(item.get("isrc"), 20).upper()
    return {"id": track_id, "title": title, "artist": _artists(item), "album": _text(album.get("title")),
            "art": cover, "duration": duration, "isrc": isrc if ISRC.fullmatch(isrc) else "",
            "explicit": item.get("explicit_lyrics") is True or _truthy(item.get("explicit_content_lyrics"))}


# ---------- the /dl/dzr descriptor ----------

def _flag(descriptor, key):
    """parseBoolean(descriptor[key], null): a bool, or "true"/"false" in any case; None when absent. Any other value
    (1, "1", "yes") isn't one the extension reads as a boolean: refused rather than guessed."""
    value = descriptor.get(key)
    if value is None:
        return None
    if isinstance(value, bool):
        return value
    if isinstance(value, str) and value.strip().lower() in ("true", "false"):
        return value.strip().lower() == "true"
    raise StreamRefused(f"Deezer's descriptor has an unreadable {key}", reason="descriptor")


def parse_descriptor(descriptor, track_id):
    """{url, encrypted} from a /dl/dzr answer, as the extension reads it. Raises StreamRefused for an unsuccessful,
    self-contradicting, foreign, preview or non-FLAC descriptor and for a URL off Deezer's CDN."""
    if not isinstance(descriptor, dict) or descriptor.get("success") is not True:
        raise StreamRefused("Deezer's gateway gave no download", reason="descriptor")
    for key in ("id", "track_id"):
        if descriptor.get(key) is not None and _id_of(descriptor.get(key)) != track_id:
            raise StreamRefused("Deezer's download is for another track", reason="other_id")
    if descriptor.get("is_preview"):  # a `preview` field (the 30 s clip's URL) is never read at all
        raise StreamRefused("Deezer gave only a preview", reason="preview")
    fmt = descriptor.get("deezer_format")
    if fmt is not None and (not isinstance(fmt, str) or fmt.strip().lower() != "flac"):
        raise StreamRefused("Deezer's download isn't FLAC", reason="not_flac")
    direct, explicit, legacy = (_flag(descriptor, k) for k in ("direct_downloadable", "requires_client_decryption",
                                                                "deezer_encrypted"))
    # resolveDescriptorDownloadURL
    if direct is True and descriptor.get("direct_download_url"):
        raw = descriptor.get("direct_download_url")
    else:
        raw = descriptor.get("download_url") or descriptor.get("direct_download_url")
    # descriptorRequiresClientDecryption: the explicit field, else !direct_downloadable, else deezer_encrypted. Two
    # of its own fields that say different things about the same bytes are refused, never resolved by precedence.
    if explicit is not None:
        encrypted = explicit
        if legacy is not None and legacy != explicit:
            raise StreamRefused("Deezer's descriptor contradicts itself about encryption", reason="descriptor")
    elif direct is not None:
        encrypted = not direct
        if legacy is not None and legacy != encrypted:
            raise StreamRefused("Deezer's descriptor contradicts itself about encryption", reason="descriptor")
    else:
        encrypted = bool(legacy)
    url = audio.checked_url(raw, CDN_HOST)
    if not url:
        raise StreamRefused("Deezer's download isn't on Deezer's CDN", reason="url")
    return {"url": url, "encrypted": encrypted}


def full_length(actual, expected):
    """The file is the song: within the catalog's whole-second rounding plus a little (at most _SLACK_S) of its
    length. A ~30 s file of a longer song is a preview; a 1 s file of a 5 s song is not the song."""
    if not actual or not expected:
        return False, "duration"
    if abs(actual - expected) <= min(_SLACK_S, 1.5 + 0.03 * expected):
        return True, ""
    return False, "preview" if actual <= 35 and expected > 45 else "duration"


# ---------- the patterned Blowfish transform ----------

def _blowfish():
    try:
        from Cryptodome.Cipher import Blowfish
    except ImportError:
        raise DependencyMissing("Reef needs pycryptodomex on the server to play Deezer: `pip install -r "
                                "requirements.txt`", reason="crypto_missing") from None
    return Blowfish


def decrypt_patterned(src, dst_fd, track_id, budget):
    """patternedFileTransform(decrypt, blowfish, cbc, no padding, segmentSize 2048, transformEvery 3, offset 0,
    transformPartial false): copy the file at `src` into `dst_fd`, every third complete 2048-byte block (counting from
    the first) decrypted with a fresh CBC cipher at the fixed IV; every other block and a short final block are copied
    unchanged. Returns the bytes written."""
    blowfish = _blowfish()
    key = blowfish_key(track_id)
    index = written = 0
    with open(src, "rb") as f:
        while True:
            buf = f.read(_READ)
            if not buf:
                break
            out = bytearray()
            for i in range(0, len(buf), BLOCK):
                block = buf[i:i + BLOCK]
                if index % 3 == 0 and len(block) == BLOCK:
                    block = blowfish.new(key, blowfish.MODE_CBC, BLOWFISH_IV).decrypt(block)
                out += block
                index += 1
            view = memoryview(out)
            while view:
                n = os.write(dst_fd, view)
                view = view[n:]
            written += len(out)
            budget.check()
    os.fsync(dst_fd)
    return written


# ---------- the source ----------

class _Op:
    """One call's cancel event and deadline, shared by its gateway requests and waits."""

    def __init__(self, cancel=None, deadline_s=GATEWAY_DEADLINE, monotonic=time.monotonic):
        self.cancel = cancel
        self._monotonic = monotonic
        self.deadline = monotonic() + deadline_s

    def remaining(self):
        return self.deadline - self._monotonic()


class Deezer(Source):
    key = "dz"
    name = "Deezer"
    can_keep = False       # keeping a gateway stream is not proven until integration
    codec_label = "FLAC"

    def __init__(self, host=None, store=None, session=None, cdn=None, tools=None, limits=None):
        self._host = host      # the signed-session host; signed_session.default_host() on first use
        self._store = store or audio.Store()
        self._session = session
        self._cdn = cdn
        self._tools = tools    # {"ffmpeg": path, "ffprobe": path} for tests; found on first use otherwise
        self._limits = limits or audio.Limits()
        self._lock = threading.Lock()
        self._epoch = 0        # bumped by clear(): nothing asked for before one is kept or returned
        self._seq = 0          # counts forget() calls
        self._gens = {}        # native id -> the _seq of its latest forget(id)
        self._meta = {}        # native id -> (meta, monotonic time)
        self._searches = {}    # (query, limit) -> ([meta], monotonic time)
        self._abort = threading.Event()  # set by clear(): in-flight work stops at its next check

    # ---------- state ----------

    def enabled(self):
        return FLAG in settings.SCHEMA and bool(settings.get(FLAG))

    def describe(self):
        return {**super().describe(), "catalog_only": False, "playback": "direct", "requires_connection": True}

    def _require_enabled(self):
        if not self.enabled():
            raise DeezerError("Deezer is off", reason="off")

    def _snapshot(self):
        """(epoch, forget count, abort event) now: work started here is stale once clear() runs or once any id it
        touches is forgotten afterwards."""
        with self._lock:
            return self._epoch, self._seq, self._abort

    def _stale(self, snap, ids=()):
        """The ids forgotten since `snap` (all of `ids` after a clear()). Called with the lock held."""
        epoch, seq, _ = snap
        if epoch != self._epoch:
            return {None, *ids}
        return {i for i in ids if self._gens.get(i, 0) > seq}

    def _current(self, snap, *ids):
        with self._lock:
            ok = not self._stale(snap, ids)
        return ok and self.enabled()

    def _fence(self, snap, *ids):
        if not self._current(snap, *ids):
            raise DeezerError("Deezer's song was dropped while it was being prepared", reason="superseded")

    def _http(self):
        if self._session is None:
            s = requests.Session()
            s.cookies.set_policy(DefaultCookiePolicy(allowed_domains=[]))
            s.trust_env = False
            self._session = s
        return self._session

    def _cdn_session(self):
        if self._cdn is None:
            self._cdn = audio.new_session()
        return self._cdn

    def _tool(self, name):
        if self._tools and self._tools.get(name):
            return self._tools[name]
        try:
            return audio.find_tool(name)
        except audio.ToolMissing as e:
            raise _from_audio(e) from None

    # ---------- public metadata ----------

    def _api(self, path, params):
        """The parsed answer of one public GET https://api.deezer.com/<path>. Redirects are refused unless they stay
        on api.deezer.com; bodies are bounded; one retry for a dropped connection or a 5xx. Deezer's own error
        objects (answered with 200) are typed."""
        query = "&".join(f"{k}={quote(str(v), safe='')}" for k, v in params)
        url = f"{API}/{path}" + (f"?{query}" if query else "")
        budget = audio.Budget(_DEADLINE_S + 10)
        try:
            for attempt in range(2):
                try:
                    status, body = self._get(url, budget)
                except audio.FetchFailed as e:
                    if attempt or e.reason != "network":
                        raise
                    continue
                if status >= 500 and not attempt:
                    continue
                break
        except audio.AudioError as e:
            raise DeezerError(f"Deezer's catalog failed: {e}", reason=e.reason) from None
        if status == 404:
            raise DeezerError("Deezer has no such track", reason="not_found")
        if status == 429:
            raise DeezerError("Deezer's catalog is rate limiting", reason="rate_limited", status=429)
        if status != 200:
            raise DeezerError(f"Deezer's catalog answered {status}", reason=f"http_{status}", status=status)
        data = _loads(body)
        if not isinstance(data, dict):
            raise DeezerError("Deezer's catalog answer isn't JSON", reason="malformed")
        error = data.get("error")
        if error:
            code = error.get("code") if isinstance(error, dict) else None
            if code == 800:
                raise DeezerError("Deezer has no such track", reason="not_found")
            if code == 4:
                raise DeezerError("Deezer's catalog is rate limiting", reason="rate_limited", status=429)
            raise DeezerError("Deezer's catalog refused the request", reason="api_error")
        return data

    def _get(self, url, budget):
        target = url
        session = self._http()
        try:
            for _ in range(_MAX_REDIRECTS + 1):
                budget.check()
                with session.get(target, headers=_API_HEADERS, timeout=budget.timeout(_TIMEOUT), stream=True,
                                 allow_redirects=False) as r:
                    if r.status_code in (301, 302, 303, 307, 308):
                        target = audio.checked_url(r.headers.get("Location"), _API_HOST, base=target)
                        if not target:
                            raise audio.Refused("Deezer redirected off api.deezer.com", "redirect")
                        continue
                    if r.status_code != 200:
                        return r.status_code, b""
                    length = audio.content_length(r.headers)
                    if length is not None and length > _API_MAX:
                        raise audio.Refused("Deezer's answer is too large", "size")
                    body = bytearray()
                    started = time.monotonic()
                    for chunk in r.iter_content(64 * 1024):
                        body += chunk
                        if len(body) > _API_MAX:
                            raise audio.Refused("Deezer's answer is too large", "size")
                        if time.monotonic() - started > _DEADLINE_S:
                            raise audio.DeadlineExceeded("Deezer's answer is too slow")
                        budget.check()
                    return 200, bytes(body)
            raise audio.Refused("Deezer redirected too many times", "redirect")
        except (requests.ConnectionError, requests.Timeout, requests.exceptions.ChunkedEncodingError) as e:
            raise audio.FetchFailed(f"Deezer's catalog is unreachable ({type(e).__name__})", "network") from None
        except requests.RequestException as e:
            raise audio.FetchFailed(f"Deezer's catalog request failed ({type(e).__name__})", "network") from None

    @staticmethod
    def _put(table, key, value):
        if len(table) >= META_MAX:
            table.pop(next(iter(table)))
        table[key] = (value, time.monotonic())

    def _remember(self, native_id, meta, snap):
        """Keep one song's metadata unless clear() or forget(native_id) ran since `snap` (checked under the same lock
        as the write). False when it wasn't kept."""
        with self._lock:
            if self._stale(snap, (native_id,)):
                return False
            self._put(self._meta, native_id, meta)
            return True

    def _remember_search(self, key, metas, snap):
        """Keep a search's songs, except one forgotten since `snap`; the listing itself only when none was."""
        with self._lock:
            stale = self._stale(snap, [m["id"] for m in metas])
            if None in stale:
                return
            for m in metas:
                if m["id"] not in stale:
                    self._put(self._meta, m["id"], m)
            if not stale:
                self._put(self._searches, key, metas)

    def search(self, q, limit=config.SEARCH_LIMIT):
        self._require_enabled()
        q = " ".join(str(q or "").split())[:QUERY_MAX]
        limit = max(1, min(int(limit), SEARCH_MAX))
        if not q:
            return []
        snap = self._snapshot()
        with self._lock:
            hit = self._searches.get((q.lower(), limit))
        if hit and time.monotonic() - hit[1] < SEARCH_TTL:
            metas = hit[0]
        else:
            body = self._api("search", [("q", q), ("limit", limit)])
            items = body.get("data")
            if not isinstance(items, list):
                raise DeezerError("Deezer's search answer has no data", reason="malformed")
            metas = [m for m in (parse_track(i) for i in items[:SEARCH_MAX]) if m][:limit]
            self._fence(snap)
            self._remember_search((q.lower(), limit), metas, snap)
        return [self._track(m) for m in metas]

    def _track(self, meta):
        t = {"id": self.track_id(meta["id"]), "title": meta["title"], "channel": meta["artist"],
             "duration": round(meta["duration"]), "source": self.key}
        if meta["art"]:
            t["thumb"] = t["art"] = meta["art"]
        for k in ("album", "isrc"):
            if meta[k]:
                t[k] = meta[k]
        if meta["explicit"]:
            t["explicit"] = True
        return t

    def track(self, native_id, fresh=False):
        """The song's metadata: remembered (META_TTL) or GET /track/<id>. Raises DeezerError (off, bad id too)."""
        self._require_enabled()
        if not is_track_id(native_id):
            raise DeezerError("Not a Deezer track id", reason="bad_id")
        snap = self._snapshot()
        with self._lock:
            hit = self._meta.get(native_id)
        if hit and not fresh and time.monotonic() - hit[1] < META_TTL:
            return hit[0]
        meta = parse_track(self._api(f"track/{native_id}", []))
        if not meta:
            raise DeezerError("Deezer's track answer isn't a full track", reason="malformed")
        if meta["id"] != native_id:
            raise DeezerError("Deezer answered with another track", reason="other_id")
        self._fence(snap, native_id)
        if not self._remember(native_id, meta, snap):
            raise DeezerError("Deezer's song was dropped while it was being prepared", reason="superseded")
        return meta

    def info(self, native_id, hint=None):
        try:
            meta = self.track(native_id)
        except (DeezerError, requests.RequestException):
            return {}
        return {"title": meta["title"], "artist": meta["artist"], "album": meta["album"], "art": meta["art"],
                "duration": round(meta["duration"]), "isrc": meta["isrc"]}

    def art(self, native_id, size):
        try:
            url = self.track(native_id)["art"]
        except (DeezerError, requests.RequestException):
            return None
        return ("redirect", url) if url and audio.checked_url(url, _ART_HOST) else None

    # ---------- signed gateway ----------

    def _signed_host(self):
        if self._host is None:
            with self._lock:
                if self._host is None:
                    try:
                        from sources import signed_session
                    except ImportError:
                        raise ConnectionNeeded("Deezer's signed-session helper isn't installed",
                                               reason="helper_missing") from None
                    self._host = signed_session.default_host()
        return self._host

    def _signed(self, op, snap, native_id, path, body, headers=None):
        """The decoded JSON of one signed POST; host errors become DeezerErrors. The fence is checked after the
        answer, so one that lands after clear()/forget() is never used."""
        self._fence(snap, native_id)
        left = op.remaining()
        if left <= 0:
            raise DeezerError("Deezer didn't answer in time", reason="deadline")
        try:
            data = self._signed_host().signed_json(PROVIDER, "POST", path, body=body, headers=headers,
                                                   cancel=op.cancel, deadline_s=min(left, 300))
        except DeezerError:
            raise
        except Exception as e:
            mapped = _from_host(e)
            if mapped is None:
                raise
            raise mapped from None
        self._fence(snap, native_id)
        if not isinstance(data, dict) or not _bounded(data):
            raise StreamRefused("Deezer's gateway answer isn't an object", reason="descriptor")
        return data

    def _ticket(self, op, snap, native_id):
        data = self._signed(op, snap, native_id, "/tickets", {"capability": "download_ticket",
                                                              "provider": TICKET_PROVIDER,
                                                              "resource_hash": ticket_hash(native_id)})
        ticket = data.get("ticket_id") or data.get("ticket")
        if not isinstance(ticket, str) or not re.fullmatch(r"[A-Za-z0-9._~:+/=-]{1,512}", ticket.strip()):
            raise DeezerError("Deezer's gateway gave no download ticket", reason="ticket")
        return ticket.strip()

    def _descriptor(self, op, snap, native_id):
        """resolveDownloadDescriptor with the host's retry contract: a fresh ticket per attempt unless the gateway
        asks to poll the same one; a deterministic absence is final."""
        ticket = None
        for attempt in range(_ATTEMPTS):
            try:
                if not ticket:
                    ticket = self._ticket(op, snap, native_id)
                payload = self._signed(op, snap, native_id, DL_PATH,
                                       {"id": native_id, "type": "track", "platform": "deezer",
                                        "url": track_url(native_id)}, headers={"X-Zarz-Ticket": ticket})
                return parse_descriptor(payload, native_id)
            except StreamRefused:
                raise
            except DeezerError as e:
                if isinstance(e, ConnectionNeeded) or e.reason in ("cancelled", "deadline", "superseded", "off"):
                    raise
                code = getattr(e, "gateway_code", "") or ""
                if _DETERMINISTIC.fullmatch(code.upper()):
                    raise DeezerError("Deezer has no download for this song", reason="not_found",
                                      status=e.status) from None
                if e.retry_mode not in ("new_ticket", "poll_existing") or not getattr(e, "retryable", False) \
                        or attempt + 1 >= _ATTEMPTS:
                    raise
                if e.retry_mode != "poll_existing":
                    ticket = None
                self._wait(op, e.retry_after)
        raise DeezerError("Deezer gave no usable answer", reason="descriptor")  # pragma: no cover

    def _wait(self, op, seconds):
        delay = min(max(float(seconds or 0), 0.5), _RETRY_SLEEP_MAX)
        if delay >= op.remaining():
            raise DeezerError("Deezer asked to wait longer than this request may", reason="rate_limited",
                              retry_after=seconds)
        if op.cancel is not None and op.cancel.wait(delay):
            raise DeezerError("Deezer request cancelled", reason="cancelled")
        if op.cancel is None:
            time.sleep(delay)

    # ---------- streams ----------

    def resolve(self, native_id, turn=None, cancel=None):
        """A direct, probed FLAC URL (unencrypted) or a decrypted, verified FLAC file (encrypted) for the whole
        song. Raises DeezerError subclasses; never returns an empty or partial answer."""
        self._require_enabled()
        snap = self._snapshot()  # before the metadata, so a forget(id) during that lookup fences this resolve too
        meta = self.track(native_id)
        cancel = _Either(cancel, snap[2])
        info = self._descriptor(_Op(cancel), snap, native_id)
        if info["encrypted"]:
            entry = self._materialize(native_id, meta, info, snap, cancel)
        else:
            entry = self._direct(native_id, meta, info, snap, cancel)
        logger.info(f"deezer id={native_id} resolve={entry['protocol']} bits={entry['bit_depth']} "
                    f"rate={entry['sample_rate']}")
        return entry

    def _direct(self, native_id, meta, info, snap, cancel):
        budget = audio.Budget(30, cancel=cancel, fence=lambda: self._current(snap, native_id))
        try:
            status, headers, head = audio.fetch(self._cdn_session(), info["url"], CDN_HOST, budget=budget,
                                                max_bytes=_PROBE_BYTES, headers=_CDN_HEADERS,
                                                rng=f"bytes=0-{_PROBE_BYTES - 1}", head=True)
        except audio.AudioError as e:
            raise _from_audio(e) from None
        total = re.fullmatch(r"bytes 0-([0-9]{1,15})/([0-9]{1,15})", (headers.get("Content-Range") or "").strip())
        if status == 206 and (not total or int(total.group(2)) < len(head)):
            raise StreamRefused("Deezer's CDN answered a part without the file's size", reason="status")
        si = audio.flac_streaminfo(head)
        if not si:
            raise StreamRefused("Deezer's file isn't plain FLAC", reason="not_flac")
        ok, why = full_length(si["duration"], meta["duration"])
        if not ok:
            raise StreamRefused("Deezer's file isn't the whole song", reason=why)
        self._fence(snap, native_id)
        return {"url": info["url"], "headers": dict(_CDN_HEADERS), "mime": "audio/flac", "ext": "flac",
                "duration": si["duration"], "codec": "flac", "bit_depth": si["bits"], "sample_rate": si["sample_rate"],
                "channels": si["channels"], "protocol": "progressive", "quality": "FLAC"}

    def _verify_decode(self, path, si, budget, ffmpeg):
        """Decode the whole FLAC file (FFmpeg, stop at the first error) into a throwaway FLAC whose STREAMINFO counts
        the samples that actually decoded; they must be every sample the file's own STREAMINFO declares."""
        check, fd = self._store.new_file(".flac")
        os.close(fd)
        try:
            argv = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-xerror", "-protocol_whitelist", "file",
                    "-f", "flac", "-i", "file:" + path, "-map", "0:a:0", "-vn", "-sn", "-dn", "-map_metadata", "-1",
                    "-c:a", "flac", "-compression_level", "0", "-threads", "2",
                    "-fs", str(self._limits.max_output_bytes + 1), "-f", "flac", "-y", "file:" + check]
            audio.run_tool(argv, budget=budget, timeout_s=self._limits.tool_timeout_s, watch=check,
                           watch_max=self._limits.max_output_bytes)
            with open(check, "rb") as f:
                decoded = audio.flac_streaminfo(f.read(64))
        finally:
            self._store.discard(check)
        if not decoded or decoded["total_samples"] != si["total_samples"] or decoded["sample_rate"] != \
                si["sample_rate"] or decoded["channels"] != si["channels"]:
            raise StreamRefused("Deezer's file doesn't decode whole", reason="duration")

    def _materialize(self, native_id, meta, info, snap, cancel):
        ffmpeg, ffprobe = self._tool("ffmpeg"), self._tool("ffprobe")
        _blowfish()  # a missing cipher is an actionable error before anything is downloaded
        limits = self._limits
        budget = audio.Budget(MATERIALIZE_DEADLINE, cancel=cancel, fence=lambda: self._current(snap, native_id))
        enc = out = None
        try:
            with audio.slot(budget):
                enc, _size = audio.download_file(self._cdn_session(), info["url"], CDN_HOST, store=self._store,
                                                 budget=budget, limits=limits, suffix=".bin", headers=_CDN_HEADERS)
                out, fd = self._store.new_file(".flac")
                try:
                    decrypt_patterned(enc, fd, native_id, budget)
                finally:
                    os.close(fd)
                self._store.discard(enc)
                enc = None
                with open(out, "rb") as f:
                    si = audio.flac_streaminfo(f.read(64))
                if not si or not si["duration"]:
                    raise StreamRefused("Deezer's decrypted audio isn't FLAC", reason="not_flac")
                probed = audio.probe(out, budget=budget, limits=limits, ffprobe=ffprobe)
                if probed["codec"] != "flac" or probed["format"] != "flac" or abs(si["duration"] - probed["duration"]) \
                        > 0.5 or si["sample_rate"] != probed["sample_rate"] or si["channels"] != probed["channels"]:
                    raise StreamRefused("Deezer's decrypted audio disagrees with itself", reason="not_flac")
                if si["duration"] > _MAX_SONG_S:
                    raise StreamRefused("Deezer's audio is longer than Reef materializes", reason="duration")
                self._verify_decode(out, si, budget, ffmpeg)
            ok, why = full_length(si["duration"], meta["duration"])
            if not ok:
                raise StreamRefused("Deezer's audio isn't the whole song", reason=why)
            size = os.stat(out).st_size
            digest = audio.sha256_file(out, budget)
            budget.check()
            tag = self._store.publish(native_id, out, lambda: self._current(snap, native_id))
            published, out = out, None
        except audio.AudioError as e:
            raise _from_audio(e) from None
        finally:
            if enc:
                self._store.discard(enc)
            if out:
                self._store.discard(out)
        return {"file": published, "mime": "audio/flac", "ext": "flac", "duration": si["duration"], "codec": "flac",
                "bit_depth": si["bits"], "sample_rate": si["sample_rate"], "channels": si["channels"], "bytes": size,
                "sha256": digest, "protocol": "file", "quality": "FLAC",
                "materialized": {"id": tag, "source": self.key}}

    def forget(self, native_id):
        """The stream failed or the player asked afresh: drop the song's file, its metadata (and any remembered search
        carrying it) and anything in flight for it. Other songs' work goes on."""
        with self._lock:
            self._seq += 1
            self._gens[native_id] = self._seq
            if len(self._gens) > META_MAX * 4:
                self._epoch += 1  # rather than forgetting a generation (which could let an old answer back in)
                self._gens.clear()
            self._meta.pop(native_id, None)
            for key in [k for k, (metas, _) in self._searches.items() if any(m["id"] == native_id for m in metas)]:
                del self._searches[key]
        self._store.forget(native_id)

    def clear(self):
        """Drop everything remembered and every materialized file; work in flight stops and keeps nothing."""
        with self._lock:
            self._epoch += 1
            self._gens.clear()
            self._meta.clear()
            self._searches.clear()
            self._abort.set()
            self._abort = threading.Event()
        self._store.clear()

    def usable(self, native_id, entry):
        # Fails closed: reused only while on, for a canonical id, and (a file) while it's still the live one.
        if not self.enabled() or not is_track_id(native_id) or not isinstance(entry, dict):
            return False
        if entry.get("protocol") == "file":
            return audio.file_entry_ok(self._store, native_id, entry)
        return entry.get("protocol") == "progressive" and isinstance(entry.get("url"), str) \
            and bool(audio.checked_url(entry["url"], CDN_HOST))

    def media_url(self, url, base=None, playlist=False):
        """The stream proxy's check (Source.media_url): `url` (resolved against `base`, for a redirect) on Deezer's
        audio CDN (CDN_HOST, never a preview host); None for anything else, for a playlist and while off."""
        if playlist or not self.enabled():
            return None
        return audio.checked_url(url, CDN_HOST, base=base)


class _Either:
    """A cancel event that is set when either the caller's or the source's (clear()) is."""

    def __init__(self, a, b):
        self._events = [e for e in (a, b) if e is not None]

    def is_set(self):
        return any(e.is_set() for e in self._events)

    def wait(self, timeout):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if self.is_set():
                return True
            time.sleep(min(0.05, max(0.0, end - time.monotonic())))
        return self.is_set()


SOURCE = Deezer()
