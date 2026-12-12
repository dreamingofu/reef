"""Qobuz (`qb`): song search, one song's tags and cover art, and the song's own full-length FLAC, all through the
signed api.zarz.moe/v2 gateway the qobuz-web extension uses. Needs a Connected signed session (sources/
signed_session.py): nothing here bootstraps one, so a missing session raises ConnectionNeeded and the UI offers
Connect.

Ported to Python from the qobuz-web extension 1.2.23 (https://github.com/zarzet/SpotiFLAC-Extension, packaged for
Mornye, Apache-2.0; see docs/sources/qobuz.md), only what Reef's Source interface needs:

- metadata: the signed GET /qbz/track/search and /qbz/track/get calls (getMetadataJSON, app_id 798273057) and the
  fields formatTrack reads from their answers. No public qobuz.com fallback, no preview URLs, no album/artist pages.
- audio (fetchProviderDownloadInfo): a download ticket from POST /tickets whose resource_hash is
  sha256("qbz:track:" + the song's full open.qobuz.com URL), then POST /dl/qbz {quality, upload_to_r2: false, id,
  type: "track", url} with that ticket in X-Zarz-Ticket. The gateway hashes body.url at consume time, so the ticket
  is minted for the same full URL, never the bare id. The answer (parseDownloadInfo) names a direct CDN URL.

The CDN URL is used only when it is https on Qobuz's own CDN host (default port, no user info), and only after a
bounded probe of its first bytes (no gateway headers, no cookies, each redirect hop checked before it is asked)
shows a real FLAC STREAMINFO whose length covers the whole song: a preview, a truncated file, an HTML page or a
gateway-wrapped URL is refused, never played. Codec, bit depth, sample rate and duration in the stream entry are
the ones the file's own STREAMINFO says; the catalog's maximum quality is metadata only.

Off (the `qobuz_web` setting absent or false) means no request at all and nothing cached served. clear() and
forget() end every call still on its way, the CDN probe included (reason superseded): nothing it brought is kept or
returned. Logs carry the song id and a result code, never a URL, a query, a ticket or an answer body.
"""
import hashlib
import logging
import re
import threading
import time
from http.cookiejar import DefaultCookiePolicy
from urllib.parse import parse_qs, urljoin, urlsplit

import requests

import settings
from ytmusic import _TTLCache

from .base import BROWSER_UA, Source
from .catalog_matching import SourceUnavailable

logger = logging.getLogger(__name__)

FLAG = "qobuz_web"
PROVIDER = "qb"                 # the signed-session scope (qobuz-web@1.2.21, as the manifest's signedSession pins it)
APP_ID = "798273057"            # qobuz-web's default `appId` setting, sent with every metadata call
TRACK_URL = "https://open.qobuz.com/track/{}"
TRACK_ID = re.compile(r"[1-9][0-9]{0,18}")  # fullmatch: ASCII digits only, no trailing newline
ART_HOSTS = ("static.qobuz.com",)
CDN_HOSTS = ("streaming-qobuz-std.akamaized.net",)  # the manifest's only CDN permission
# Qobuz format id -> the /dl/qbz `quality` (mapMusicDLQuality) and the most a file of it can be (bits, Hz).
QUALITIES = {"6": ("cd", 16, 48000), "7": ("hi-res", 24, 96000), "27": ("hi-res-max", 24, 192000)}
CHAINS = {"27": ("27", "7", "6"), "7": ("7", "6"), "6": ("6",)}  # qualityFallbackChain
DEFAULT_QUALITY = "6"           # lossless CD FLAC
SAMPLE_RATES = (44100, 48000, 88200, 96000, 176400, 192000)
BIT_DEPTHS = (16, 24)
DEADLINE = 30                   # seconds for one call: gateway, retries and probe included
SEARCH_MAX = 25
QUERY_MAX = 200
META_TTL, META_MAX = 300, 500   # qobuz-web's metadataCacheTtlMs / metadataCacheMaxEntries
SEARCH_TTL = 60                 # searchCacheTtlMs
MISS_TTL = 30                   # negativeCacheTtlMs
DL_ATTEMPTS = 2                 # one more /dl/qbz when the gateway says new_ticket / poll_existing
RETRY_WAIT_MAX = 5
PROBE_BYTES = 64 * 1024         # first bytes read from the CDN: ID3 + fLaC + STREAMINFO fit easily
PROBE_TIMEOUT = (4, 10)
MAX_REDIRECTS = 3
URL_MAX = 4096
TEXT_MAX = 500
DURATION_SLACK = 10             # seconds a file may differ from the catalog length (validateDownloadedDuration)
EXPIRY_MARGIN = 60              # a CDN URL whose `etsp` is this close is not handed out again
NUMBER_MAX = 2 ** 53            # a larger JSON number is malformed (and a huge int can't even become a float)
TICKET = re.compile(r"[A-Za-z0-9._~:+/=-]{1,512}")  # what the host accepts in X-Zarz-Ticket
URL_KEYS = ("download_url", "url", "link")
_IMAGE_SIZE = re.compile(r"_\d+\.jpg$")
_CREDIT_ROLE = re.compile(r"(?:main|featured)[\s_-]*artist", re.IGNORECASE)
_AUDIO_TYPES = ("audio/flac", "audio/x-flac", "application/octet-stream", "binary/octet-stream")


# ---------- errors: messages are fixed text and public fields, never a URL, ticket or answer body ----------

class QobuzError(SourceUnavailable):
    """Qobuz can't answer this now; `reason` says why (off, network, deadline, cancelled, superseded, http_<n>,
    the gateway's typed code, shape, ...)."""
    code = "source_unavailable"

    def __init__(self, message, reason="", status=0, retry_after=0, retry_mode=""):
        super().__init__(message)
        self.reason = reason
        self.status = status
        self.retry_after = retry_after
        self.retry_mode = retry_mode


class ConnectionNeeded(QobuzError):
    """No usable signed session (reason: helper_missing, not_connected, expired, invalid): the owner has to Connect."""
    code = "connection_required"


class VerificationNeeded(ConnectionNeeded):
    """The gateway wants this session verified again: Connect again."""
    code = "verification_required"


class StreamRefused(QobuzError):
    """What the gateway or the CDN gave is not the song's full FLAC (reason: not_found, not_streamable, descriptor,
    url, preview, truncated, not_flac, quality, expired)."""
    code = "stream_refused"


def _from_host(e):
    """The QobuzError for an error the signed-session host raised (matched by its typed `code`, so a host built
    without the real module behaves the same), or None for anything else."""
    code = getattr(e, "code", None)
    if not isinstance(code, str) or not hasattr(e, "provider"):
        return None
    reason = getattr(e, "reason", "") or ""
    if code == "verification_required":
        return VerificationNeeded("Qobuz asks to verify the connection: Connect again", reason="verify")
    if code == "connection_required":
        return ConnectionNeeded("Qobuz isn't connected: Connect first", reason=reason or "not_connected")
    if code in ("gateway_error", "provider_unavailable"):
        status = getattr(e, "status", 0) or 0
        gateway = getattr(e, "gateway_code", "") or ""
        what = "Qobuz is unavailable right now" if code == "provider_unavailable" else "Qobuz's gateway refused"
        return QobuzError(f"{what}: HTTP {status}" + (f" {gateway}" if gateway else ""),
                          reason=gateway.lower() or f"http_{status}", status=status,
                          retry_after=_number(getattr(e, "retry_after", 0)) or 0,
                          retry_mode=getattr(e, "retry_mode", "") or "")
    messages = {"cancelled": "Qobuz request cancelled", "deadline_exceeded": "Qobuz didn't answer in time",
                "superseded": "Qobuz's connection was cleared during the request",
                "network_error": "Qobuz's gateway is unreachable",
                "protocol_error": "Qobuz's gateway answer is unreadable",
                "request_refused": "Reef refused the Qobuz request",
                "unknown_provider": "Qobuz has no signed-session scope",
                "store_error": "Qobuz's connection record can't be read"}
    return QobuzError(messages.get(code, "Qobuz's signed request failed"),
                      reason={"deadline_exceeded": "deadline"}.get(code, code))


# ---------- parsing (formatTrack / parseDownloadInfo) ----------

def _text(value):
    return value.strip()[:TEXT_MAX] if isinstance(value, str) else ""


def _number(value):
    """A number in (0, NUMBER_MAX], else None: bools, NaN, infinities and huge ints are not numbers (comparing,
    never converting, so a huge JSON int can't raise OverflowError)."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not 0 < value <= NUMBER_MAX:
        return None
    return value


def _id(value):
    """A canonical numeric id from an int or a digit string, else "" (a huge int is never turned into text)."""
    if isinstance(value, int) and not isinstance(value, bool):
        value = str(value) if 0 < value < 10 ** 19 else ""
    return value if isinstance(value, str) and TRACK_ID.fullmatch(value) else ""


def _titled(obj):
    """trackDisplayTitle / albumDisplayTitle: the title, plus " (version)" unless the title already says it."""
    title, version = _text(obj.get("title")), _text(obj.get("version"))
    if not title or not version or version.lower() in title.lower():
        return title
    return f"{title} ({version})"


def _add(names, seen, value):
    text = _text(value)
    if text and text.lower() not in seen:
        seen.add(text.lower())
        names.append(text)


def _artists(track):
    """trackArtistName: the performer, the `artists` list, then main/featured artists of the `performers` credits;
    the album artist only when none of those names anyone."""
    names, seen = [], set()
    performer = track.get("performer")
    _add(names, seen, performer.get("name") if isinstance(performer, dict) else None)
    for artist in track.get("artists") if isinstance(track.get("artists"), list) else []:
        _add(names, seen, artist.get("name") if isinstance(artist, dict) else None)
    credits = track.get("performers")
    for group in re.split(r"\s+-\s+", credits[:4000]) if isinstance(credits, str) else []:
        parts = re.split(r"\s*,\s*", group)
        if len(parts) >= 2 and _CREDIT_ROLE.search(",".join(parts[1:])):
            _add(names, seen, parts[0])
    if not names:
        album = track.get("album") if isinstance(track.get("album"), dict) else {}
        artist = album.get("artist")
        _add(names, seen, artist.get("name") if isinstance(artist, dict) else None)
    return ", ".join(names)


def _allowed(url, hosts):
    """https to one of `hosts` on the default port, with no user info or fragment, printable ASCII only."""
    if not isinstance(url, str) or not 0 < len(url) <= URL_MAX or not all(0x21 <= ord(c) < 0x7F for c in url) \
            or "\\" in url:
        return False
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError:
        return False
    return parts.scheme == "https" and parts.hostname in hosts and "@" not in parts.netloc and port in (None, 443) \
        and not parts.fragment and parts.path.startswith("/")


def _image(album, *sizes):
    """The first of the album's `image` sizes that is on Qobuz's image host, else ""."""
    image = album.get("image") if isinstance(album.get("image"), dict) else {}
    for size in sizes:
        url = _text(image.get(size))
        if _allowed(url, ART_HOSTS):
            return url
    return ""


def _meta(track):
    """{id, title, artists, album, duration, art, thumb, isrc, explicit, streamable, max_quality} of a track object
    from /qbz/track/search or /qbz/track/get, else None."""
    if not isinstance(track, dict):
        return None
    tid, title = _id(track.get("id")), _titled(track)
    if not tid or not title:
        return None
    album = track.get("album") if isinstance(track.get("album"), dict) else {}
    large = _image(album, "large", "small", "thumbnail")
    duration = _number(track.get("duration"))
    bits, rate = _number(track.get("maximum_bit_depth")), _number(track.get("maximum_sampling_rate"))
    isrc = _text(track.get("isrc")).upper()
    return {"id": tid, "title": title, "artists": _artists(track), "album": _titled(album),
            "duration": round(duration) if duration else None,
            "art": _IMAGE_SIZE.sub("_max.jpg", large) if large else "",  # upscaleImageURL
            "thumb": _image(album, "small", "thumbnail", "large"),
            "isrc": isrc if re.fullmatch(r"[A-Z]{2}[A-Z0-9]{3}[0-9]{7}", isrc) else "",
            "explicit": track.get("parental_warning") is True,
            "streamable": track.get("streamable") is not False,
            # qobuzAudioQualityLabel: the catalog's maximum, metadata only (the stream says what it really is)
            "max_quality": f"{int(bits)}bit/{rate:g}kHz" if bits and rate else ""}


def ticket_hash(native_id):
    """signedTicket's resource_hash for the song: over its full open.qobuz.com URL, as /dl/qbz's body.url is."""
    return hashlib.sha256(f"qbz:track:{TRACK_URL.format(native_id).lower()}".encode()).hexdigest()


def _descriptor(payload, native_id, duration):
    """parseDownloadInfo, strictly: (cdn url, bit depth or None, sample rate in Hz or None)."""
    if not isinstance(payload, dict):
        raise StreamRefused("Qobuz's download answer isn't an object", reason="descriptor")
    nested = payload.get("data") if isinstance(payload.get("data"), dict) else {}
    for key in ("error", "detail"):
        value = payload.get(key)
        if value not in (None, False) and not (isinstance(value, str) and not value.strip()):
            raise StreamRefused("Qobuz's download answer is an error", reason="descriptor")
    if payload.get("success") is False or nested.get("success") is False:
        raise StreamRefused("Qobuz's download answer is an error", reason="descriptor")
    for src in (payload, nested):
        for key in ("id", "track_id"):
            if src.get(key) is not None and _id(src.get(key)) != native_id:
                raise StreamRefused("Qobuz's download answer names another song", reason="descriptor")
        if any(src.get(k) is True for k in ("sample", "preview", "is_preview")):
            raise StreamRefused("Qobuz offered a preview, not the song", reason="preview")
        length = _number(src.get("duration"))
        if length is not None and duration and length < duration - DURATION_SLACK:
            raise StreamRefused("Qobuz offered a preview, not the song", reason="preview")
    urls = [v for src in (payload, nested) for v in (src.get(k) for k in URL_KEYS) if v not in (None, "")]
    if not urls:
        raise StreamRefused("Qobuz's download answer has no stream URL", reason="descriptor")
    if not all(isinstance(u, str) for u in urls) or len({u.strip() for u in urls}) != 1:
        raise StreamRefused("Qobuz's download answer names different stream URLs", reason="descriptor")
    url = urls[0].strip()
    if not _allowed(url, CDN_HOSTS):
        raise StreamRefused("Qobuz's stream URL is not on Qobuz's CDN", reason="url")
    query = parse_qs(urlsplit(url).query)
    if any(v.lower() in ("1", "true") for v in query.get("sample", [])):
        raise StreamRefused("Qobuz offered a preview, not the song", reason="preview")
    if any(v not in QUALITIES for v in query.get("fmt", [])):
        raise StreamRefused("Qobuz's stream URL is not a FLAC format", reason="quality")

    def first(key):
        for src in (payload, nested):
            if src.get(key) not in (None, 0, ""):
                value = _number(src.get(key))
                if value is None:
                    raise StreamRefused(f"Qobuz's download answer has an unreadable {key}", reason="descriptor")
                return value
        return None

    bits, rate = first("bit_depth"), first("sampling_rate")
    if rate is not None and rate < 1000:
        rate = rate * 1000  # kHz
    return url, int(bits) if bits else None, round(rate) if rate else None


def _streaminfo(data):
    """(sample rate, bits, channels, total samples) of a FLAC file's first bytes (an ID3v2 tag before it skipped),
    else None. Only a real STREAMINFO counts: right type, length 34, sane block sizes, a known length."""
    offset = 0
    if data[:3] == b"ID3" and len(data) >= 10:
        size = data[6:10]
        if any(b & 0x80 for b in size):
            return None
        offset = 10 + (size[0] << 21 | size[1] << 14 | size[2] << 7 | size[3]) + (10 if data[5] & 0x10 else 0)
    head = data[offset:offset + 42]
    if len(head) < 42 or head[:4] != b"fLaC" or head[4] & 0x7F != 0 or int.from_bytes(head[5:8], "big") != 34:
        return None
    info = head[8:42]
    min_block, max_block = int.from_bytes(info[0:2], "big"), int.from_bytes(info[2:4], "big")
    x = int.from_bytes(info[10:18], "big")
    rate, channels, bits, total = x >> 44, ((x >> 41) & 7) + 1, ((x >> 36) & 31) + 1, x & ((1 << 36) - 1)
    if min_block < 16 or max_block < min_block or rate <= 0 or total <= 0:
        return None
    return rate, bits, channels, total


def _etsp(url):
    """The CDN URL's `etsp` expiry (Unix seconds), None when it names none, 0 when it names an unreadable one."""
    values = parse_qs(urlsplit(url).query).get("etsp")
    if not values:
        return None
    return int(values[0]) if len(values) == 1 and values[0].isdigit() and len(values[0]) <= 12 else 0


class _Op:
    """One call's deadline, cancel event and the source generation it started in. Checked before every request and
    retry, after the last bytes of an answer and before anything is kept or returned: the source turned off, a
    clear() or forget() since the call began, a cancel or the deadline ends the call with a typed error."""

    def __init__(self, source, cancel=None, deadline_s=DEADLINE):
        self.source = source
        self.cancel = cancel
        self.epoch = source._epoch
        self.end = time.monotonic() + deadline_s

    def check(self):
        self.source._require()
        if self.source._epoch != self.epoch:
            raise QobuzError("Qobuz was cleared during the request", reason="superseded")
        if self.cancel is not None and self.cancel.is_set():
            raise QobuzError("Qobuz request cancelled", reason="cancelled")
        if time.monotonic() >= self.end:
            raise QobuzError("Qobuz didn't answer in time", reason="deadline")

    def left(self):
        self.check()
        return self.end - time.monotonic()


class Qobuz(Source):
    key = "qb"
    name = "Qobuz"
    can_keep = False       # keeping a gateway stream is not proven until integration
    codec_label = "FLAC"
    catalog_only = False   # plays Qobuz's own audio

    def __init__(self, host=None, cdn=None, quality=DEFAULT_QUALITY, sleep=None, clock=time.time):
        if quality not in QUALITIES:
            raise ValueError(f"unsupported Qobuz quality {quality!r}")
        self._host = host      # the signed-session host; default_host() on first use
        self._cdn = cdn        # requests.Session for the CDN probe; built on first use
        self.quality = quality
        self._sleep = sleep
        self._clock = clock
        self._lock = threading.Lock()
        self._epoch = 0        # bumped by clear and forget: a call begun before it is not kept or returned after it
        self._tracks = _TTLCache(META_TTL, META_MAX)   # native id -> meta
        self._misses = _TTLCache(MISS_TTL, 256)        # native id -> True: the gateway said there's no such song
        self._searches = _TTLCache(SEARCH_TTL, 128)

    def enabled(self):
        return FLAG in settings.SCHEMA and bool(settings.get(FLAG))

    def _require(self):
        if not self.enabled():
            raise QobuzError("Qobuz is off", reason="off")

    def describe(self):
        return {**super().describe(), "catalog_only": False, "playback": "direct", "requires_connection": True}

    # ---------- signed gateway ----------

    def _signed_host(self):
        with self._lock:
            if self._host is None:
                try:
                    from sources import signed_session
                except ImportError:
                    raise ConnectionNeeded("Qobuz's signed-session helper isn't installed",
                                           reason="helper_missing") from None
                self._host = signed_session.default_host()
            return self._host

    def _signed(self, op, method, path, body=None, query=None, headers=None):
        """The decoded JSON of one signed gateway request; host errors become QobuzErrors (never an empty answer)."""
        op.check()
        host = self._signed_host()
        try:
            data = host.signed_json(PROVIDER, method, path, body=body, query=query, headers=headers,
                                    cancel=op.cancel, deadline_s=op.left())
        except Exception as e:
            mapped = _from_host(e)
            if mapped is None:
                raise
            raise mapped from None
        op.check()  # turned off, cleared, cancelled or out of time while the answer was on its way: not used
        return data

    def _keep(self, cache, key, value, op):
        """Cache `value` unless clear or forget ran since `op` began or the source was turned off."""
        with self._lock:
            if op.epoch == self._epoch and self.enabled():
                cache.put(key, value)

    # ---------- catalog ----------

    def _track(self, meta):
        return {"id": self.track_id(meta["id"]), "title": meta["title"], "channel": meta["artists"],
                "duration": meta["duration"], "thumb": meta["thumb"], "art": meta["art"], "source": self.key,
                "album": meta["album"], "isrc": meta["isrc"], "explicit": meta["explicit"], "codec": "flac",
                "max_quality": meta["max_quality"]}

    def search(self, q, limit=10, cancel=None):
        self._require()
        q = " ".join(str(q or "").split())[:QUERY_MAX]
        limit = max(1, min(int(limit or 10), SEARCH_MAX))
        if not q:
            return []
        op = _Op(self, cancel)
        hit = self._searches.get((q.lower(), limit))
        if hit is not None:
            op.check()
            return [dict(t) for t in hit]
        data = self._signed(op, "GET", "/qbz/track/search",
                            query={"query": q, "limit": limit, "offset": 0, "app_id": APP_ID})
        tracks = data.get("tracks") if isinstance(data, dict) else None
        items = tracks.get("items") if isinstance(tracks, dict) else tracks
        if not isinstance(items, list):
            raise QobuzError("Qobuz's search answer changed shape", reason="shape")
        out, seen = [], set()
        for item in items:
            meta = _meta(item)
            if meta is None or not meta["streamable"] or meta["id"] in seen:
                continue
            seen.add(meta["id"])
            self._keep(self._tracks, meta["id"], meta, op)
            out.append(self._track(meta))
            if len(out) >= limit:
                break
        self._keep(self._searches, (q.lower(), limit), [dict(t) for t in out], op)
        op.check()
        return out

    def lookup(self, native_id, cancel=None, op=None):
        """The song's meta, None when the gateway says there is no such song. Raises when Qobuz is off (nothing
        cached is served then), not connected, can't be asked, or answers with another song."""
        self._require()
        if not isinstance(native_id, str) or not TRACK_ID.fullmatch(native_id):
            return None
        op = op or _Op(self, cancel)
        hit = self._tracks.get(native_id)
        if hit is not None:
            op.check()
            return dict(hit)
        if self._misses.get(native_id):
            op.check()
            return None
        try:
            data = self._signed(op, "GET", "/qbz/track/get", query={"track_id": native_id, "app_id": APP_ID})
        except QobuzError as e:
            if type(e) is QobuzError and e.status == 404:
                self._keep(self._misses, native_id, True, op)
                op.check()
                return None
            raise
        if not isinstance(data, dict) or data.get("id") is None:
            raise QobuzError("Qobuz's track answer changed shape", reason="shape")
        if _id(data.get("id")) != native_id:
            raise QobuzError("Qobuz answered with another song", reason="wrong_id")  # never kept as this id's tags
        meta = _meta(data)
        if meta is None:
            raise QobuzError("Qobuz's track answer changed shape", reason="shape")
        self._keep(self._tracks, native_id, meta, op)
        op.check()
        return dict(meta)

    def info(self, native_id, hint=None):
        """The song's tags from Qobuz; `hint` is never used in their place. Raises like lookup."""
        meta = self.lookup(native_id)
        if not meta:
            return {}
        return {"title": meta["title"], "artist": meta["artists"], "album": meta["album"],
                "duration": meta["duration"], "art": meta["art"] or None, "isrc": meta["isrc"] or None}

    def art(self, native_id, size):
        if not self.enabled():
            return None
        try:
            meta = self.lookup(native_id) or {}
        except QobuzError as e:
            logger.warning(f"qobuz art id={native_id} result={e.code}:{e.reason}")  # lookup took only canonical ids
            return None
        url = meta.get("thumb") if size <= 230 and meta.get("thumb") else meta.get("art")
        return ("redirect", url) if url and _allowed(url, ART_HOSTS) else None

    # ---------- stream ----------

    def _ticket(self, op, native_id):
        data = self._signed(op, "POST", "/tickets", body={
            "capability": "download_ticket", "provider": "qbz", "resource_hash": ticket_hash(native_id)})
        ticket = data.get("ticket_id") or data.get("ticket") if isinstance(data, dict) else None
        if not isinstance(ticket, str) or not TICKET.fullmatch(ticket.strip()):
            raise QobuzError("Qobuz's ticket answer has no usable ticket", reason="ticket")
        return ticket.strip()

    def _download_info(self, op, native_id, code):
        """The /dl/qbz answer for one quality: a fresh ticket per attempt, the same one when the gateway says
        poll_existing; at most DL_ATTEMPTS."""
        ticket = None
        for attempt in range(DL_ATTEMPTS):
            if ticket is None:
                ticket = self._ticket(op, native_id)
            try:
                return self._signed(op, "POST", "/dl/qbz", headers={"X-Zarz-Ticket": ticket}, body={
                    "quality": QUALITIES[code][0], "upload_to_r2": False, "id": native_id, "type": "track",
                    "url": TRACK_URL.format(native_id)})
            except ConnectionNeeded:
                raise
            except QobuzError as e:
                if e.retry_mode not in ("new_ticket", "poll_existing") or attempt == DL_ATTEMPTS - 1:
                    raise
                if e.retry_mode == "new_ticket":
                    ticket = None
                self._wait(min(max(e.retry_after, 0.25), RETRY_WAIT_MAX), op)
        raise QobuzError("Qobuz's download kept failing", reason="retries")  # not reached

    def _wait(self, seconds, op):
        if seconds >= op.left():
            raise QobuzError("Qobuz didn't answer in time", reason="deadline")
        if self._sleep is not None:
            self._sleep(seconds)
        elif op.cancel is not None:
            op.cancel.wait(seconds)
        else:
            time.sleep(seconds)
        op.check()

    def _session(self):
        with self._lock:
            if self._cdn is None:
                session = requests.Session()
                session.cookies.set_policy(DefaultCookiePolicy(allowed_domains=[]))  # no cookies, ever
                session.max_redirects = 0
                self._cdn = session
            return self._cdn

    def _probe(self, op, url):
        """(final url, first bytes, total length or None) of the CDN file: a bounded Range GET with no gateway
        headers or cookies, each redirect hop (the first and the last too) checked for host and expiry before it is
        asked, and the call checked again once the last bytes are in."""
        session = self._session()
        for _ in range(MAX_REDIRECTS + 1):
            if not _allowed(url, CDN_HOSTS):
                raise StreamRefused("Qobuz's stream URL is not on Qobuz's CDN", reason="url")
            if not self._fresh(url):
                raise StreamRefused("Qobuz's stream URL has expired", reason="expired")
            left = op.left()
            try:
                r = session.get(url, headers={"User-Agent": BROWSER_UA, "Range": f"bytes=0-{PROBE_BYTES - 1}",
                                              "Accept-Encoding": "identity"}, stream=True, allow_redirects=False,
                                timeout=(min(PROBE_TIMEOUT[0], left), min(PROBE_TIMEOUT[1], left)))
            except requests.Timeout:
                raise QobuzError("Qobuz's CDN didn't answer in time", reason="deadline") from None
            except requests.RequestException:
                raise QobuzError("Qobuz's CDN is unreachable", reason="network") from None
            try:
                status = int(r.status_code)
                if status in (301, 302, 303, 307, 308):
                    location = r.headers.get("Location")
                    if not isinstance(location, str) or not location:
                        raise StreamRefused("Qobuz's CDN redirected nowhere", reason="url")
                    try:
                        url = urljoin(url, location.strip())
                    except ValueError:  # e.g. "https://[": refused before it is asked, its text never shown
                        raise StreamRefused("Qobuz's CDN redirected to an unreadable URL", reason="url") from None
                    continue
                if status in (403, 404, 410):
                    raise StreamRefused(f"Qobuz's CDN refused the stream: HTTP {status}", reason="expired")
                if status not in (200, 206):
                    raise QobuzError(f"Qobuz's CDN answered HTTP {status}", reason=f"http_{status}", status=status)
                kind = (r.headers.get("Content-Type") or "").split(";")[0].strip().lower()
                if kind and kind not in _AUDIO_TYPES:
                    raise StreamRefused("Qobuz's CDN answered with something that isn't audio", reason="not_flac")
                data = bytearray()
                try:
                    for chunk in r.iter_content(16384):
                        op.check()
                        data += chunk
                        if len(data) >= PROBE_BYTES:
                            break
                except requests.RequestException:
                    raise QobuzError("Qobuz's CDN answer was cut off", reason="network") from None
                op.check()  # cancelled, cleared, forgotten or turned off while the last bytes came in
                # ASCII digits, bounded: str.isdigit() takes other digits int() refuses, and int() of a huge one raises
                if status == 206:
                    m = re.fullmatch(r"\s*bytes\s+0-[0-9]{1,15}\s*/\s*([0-9]{1,15})\s*",
                                     r.headers.get("Content-Range") or "")
                else:
                    m = re.fullmatch(r"\s*([0-9]{1,15})\s*", r.headers.get("Content-Length") or "")
                total = int(m.group(1)) if m else None
                return url, bytes(data[:PROBE_BYTES]), total
            finally:
                r.close()
        raise StreamRefused("Qobuz's CDN redirected too many times", reason="url")

    def _stream(self, op, native_id, code, meta):
        """The stream entry for one quality, or raises StreamRefused / QobuzError."""
        url, bits, rate = _descriptor(self._download_info(op, native_id, code), native_id, meta["duration"])
        url, head, total = self._probe(op, url)  # the descriptor's URL and every hop checked, expiry included
        info = _streaminfo(head)
        if info is None:
            raise StreamRefused("Qobuz's stream isn't a FLAC file", reason="not_flac")
        f_rate, f_bits, channels, samples = info
        _, max_bits, max_rate = QUALITIES[code]
        if f_rate not in SAMPLE_RATES or f_bits not in BIT_DEPTHS or channels > 2 or f_bits > max_bits \
                or f_rate > max_rate or (bits and bits != f_bits) or (rate and rate != f_rate):
            raise StreamRefused("Qobuz's stream isn't the quality it says", reason="quality")
        seconds = samples / f_rate
        if seconds < meta["duration"] - DURATION_SLACK:
            raise StreamRefused("Qobuz's stream is shorter than the song", reason="truncated")
        if total is not None and total < len(head):
            raise StreamRefused("Qobuz's stream is shorter than its header", reason="truncated")
        return {"url": url, "headers": {"User-Agent": BROWSER_UA}, "mime": "audio/flac", "ext": "flac",
                "duration": round(seconds, 3), "codec": "flac", "sample_rate": f_rate, "bit_depth": f_bits,
                "channels": channels, "bitrate": round(total * 8 / seconds / 1000) if total else None,
                "quality": f"FLAC {f_bits}-bit/{f_rate / 1000:g} kHz", "requested_format": code,
                "protocol": "progressive"}

    def resolve(self, native_id, turn=None, cancel=None):
        self._require()
        if not isinstance(native_id, str) or not TRACK_ID.fullmatch(native_id):
            raise StreamRefused("Not a Qobuz song id", reason="id")
        op = _Op(self, cancel)
        meta = self.lookup(native_id, op=op)
        if not meta:
            raise StreamRefused("Qobuz has no such song", reason="not_found")
        if not meta["streamable"]:
            raise StreamRefused("Qobuz doesn't stream this song", reason="not_streamable")
        if not meta["duration"]:
            raise StreamRefused("Qobuz gave no song length to check the stream against", reason="descriptor")
        last = None
        for code in CHAINS[self.quality]:
            try:
                entry = self._stream(op, native_id, code, meta)
            except ConnectionNeeded:
                raise
            except QobuzError as e:
                logger.info(f"qobuz resolve id={native_id} quality={code} result={e.code}:{e.reason}")
                if e.reason in ("off", "cancelled", "deadline", "superseded"):
                    raise
                last = e
                continue
            op.check()  # nothing ended the call between the probe and here
            logger.info(f"qobuz resolve id={native_id} quality={code} result=ok bits={entry['bit_depth']} "
                        f"rate={entry['sample_rate']}")
            return entry
        raise last

    def _hooked(self, native_id):
        """Whether the stream hooks may act on `native_id`: never while off or for a non-canonical id."""
        return self.enabled() and isinstance(native_id, str) and bool(TRACK_ID.fullmatch(native_id))

    def _fresh(self, url):
        """Whether a CDN URL may still be used: no `etsp`, or a readable one more than EXPIRY_MARGIN away."""
        expiry = _etsp(url)
        return expiry is None or expiry != 0 and expiry - self._clock() > EXPIRY_MARGIN

    def usable(self, native_id, entry):
        """A cached entry is reused only while on: Qobuz's CDN URL, FLAC, and not about to expire."""
        if not self._hooked(native_id) or not isinstance(entry, dict) or entry.get("mime") != "audio/flac" \
                or not _allowed(entry.get("url"), CDN_HOSTS):
            return False
        return self._fresh(entry["url"])

    def media_url(self, url, base=None, playlist=False):
        """The stream proxy's check (Source.media_url): `url` (resolved against `base`, for a redirect) when it is a
        file on Qobuz's CDN (CDN_HOSTS); None for anything else, for a playlist and while off."""
        if playlist or not self.enabled() or not isinstance(url, str):
            return None
        if base is not None:
            try:
                url = urljoin(base, url)
            except ValueError:
                return None
        return url if _allowed(url, CDN_HOSTS) else None

    def failed(self, native_id, entry, verdict):
        if self._hooked(native_id):
            logger.info(f"qobuz stream id={native_id} failed={verdict}")

    def forget(self, native_id):
        """Drop the song's cached tags, so the next resolve asks the gateway again (the connection stays). Like clear,
        it ends every call still on its way (one generation for the whole source), so no answer asked before it is
        kept or returned after it."""
        if self._hooked(native_id):
            with self._lock:
                self._epoch += 1
                for cache in (self._tracks, self._misses):
                    with cache.lock:
                        cache.data.pop(native_id, None)

    def clear(self):
        """Forget every cached song and search; calls still on their way end as superseded, nothing they bring is kept
        or returned. The signed session is the host's (cleared there)."""
        with self._lock:
            self._epoch += 1
            self._tracks.clear()
            self._misses.clear()
            self._searches.clear()


SOURCE = Qobuz()
