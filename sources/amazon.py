"""Amazon Music (`am`): song search and one song's tags and cover art from Amazon Music's public web endpoints, and
the song's own full-length FLAC through the signed api.zarz.moe/v2 gateway the amazon extension uses. The audio
needs a Connected signed session (sources/signed_session.py, scope "am"): nothing here bootstraps one, so a missing
session raises ConnectionNeeded and the UI offers Connect. Off unless an `amazon_music` setting exists and is on (it
doesn't yet: the source is wired in by a later integration step), and not registered in sources.ALL.

Ported to Python from the amazon extension 2.3.14 (registry `amazon`; signed appVersion amzn@2.3.12;
docs/sources/amazon.md), only what Reef's Source interface needs. Its JavaScript was read as data, never run:

- public config (initSession): POST https://music.amazon.com/config.json?skipToken=false&clientApplication=skyfire
  gives an anonymous web-player deviceId, sessionId and CSRF triple; no login, no cookie is kept or sent. A config
  without them is "unavailable": nothing is made up in its place (the extension's random fallback is not ported).
- metadata (callShowSearch / callShowHome): POST https://na.mesk.skill.music.a2z.com/api/showSearch and /showHome
  (na.web.skill.music.a2z.com when mesk fails) with the extension's exact JSON body, whose `headers` carry that
  config and an empty x-amzn-authentication accessToken. Songs come from the extension's widget rows
  (DescriptiveRowItemElement / SquareHorizontalItemElement) and the page's schema.org JSON-LD; only rows and
  records naming the asked ASIN count: an album header never becomes a song's title, and a page about another
  ASIN is refused, not relabelled. Cover art only from https://m.media-amazon.com/images/I/.
- audio (callZarzMedia): a download ticket from POST /tickets {capability: "download_ticket", provider:
  "amazeamazeamaze", resource_hash: sha256("amazeamazeamaze:track:<asin lower-cased>")}, then POST
  /dl/amazeamazeamaze {asin, codec: "flac"} with that ticket in X-Zarz-Ticket. The answer (an array's first object,
  or an object) names audio.url, audio.key, audio.codec, audio.sampleRate and audio.bitDepth|bitsPerSample.

What plays: the song's FLAC, whole. The file is always materialized on the server (sources/gateway_audio.py):
downloaded from Amazon's CloudFront CDN with bounds, its MP4 boxes checked (one sound track whose one sample entry
is FLAC; protected only as CENC, "cenc" AES-CTR), then the local FFmpeg decrypts it with the gateway's 16-byte key
(-decryption_key, as the extension's ffmpeg.mov_key strategy) and decodes it to a FLAC file whose decoded samples
are the stream's (lossless re-encode, so STREAMINFO carries the real length), stopping at the first decode error.
That file is probed (FFprobe and its own STREAMINFO), checked against the song's catalog length and only then handed
on as a file entry. Encrypted bytes are never handed on; Opus, E-AC-3, AC-4 (Atmos), another protection scheme, a
preview or another track are refused with a typed error.

The key is used only as that one FFmpeg option value for the run (the root-approved tradeoff: same-user process
inspection can see it while FFmpeg runs); it is never logged, kept, written to a file or put in an error, a path or a
returned field, and FFmpeg's stderr is discarded. Every URL from an answer is checked (https, default port, no
userinfo, each redirect hop checked first); the gateway's signed headers never go to the CDN. Logs carry the ASIN
and a result code, never a URL, a ticket, a key, a config field or an answer body.
"""
import hashlib
import json
import logging
import math
import os
import re
import secrets
import threading
import time
from http.cookiejar import DefaultCookiePolicy
from urllib.parse import parse_qsl, quote, urlsplit

import requests

import config
import settings

from . import gateway_audio as audio
from .base import Source
from .catalog_matching import SourceUnavailable

logger = logging.getLogger(__name__)

FLAG = "amazon_music"
PROVIDER = "am"               # the signed-session scope (amzn@2.3.12, as the manifest's signedSession pins it)
TICKET_PROVIDER = "amazeamazeamaze"  # the provider word the extension's signedTicket() hashes and sends
DL_PATH = "/dl/amazeamazeamaze"
MUSIC = "https://music.amazon.com"   # CONFIG.musicBaseURL (US catalog)
CONFIG_URL = MUSIC + "/config.json?skipToken=false&clientApplication=skyfire"
SKILL = "https://na.mesk.skill.music.a2z.com/api"  # CONFIG.skillBaseURL
SKILL_WEB = "https://na.web.skill.music.a2z.com/api"
CATALOG_TRACK = "cosmicTrack/displayCatalogTrack"  # callDisplayCatalogTrack, for showHome's skeleton song pages
APP_VERSION, DEVICE_FAMILY, DEVICE_MODEL, TERRITORY = "1.0.9678.0", "WebPlayer", "WEBPLAYER", "US"
USER_AGENT = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) "
              "Chrome/152.0.0.0 Safari/537.36")  # one of the extension's USER_AGENTS
ASIN = re.compile(r"B[0-9A-Z]{9}")   # ASIN_REGEX; fullmatch, ASCII only
ISRC = re.compile(r"[A-Z]{2}[A-Z0-9]{3}[0-9]{7}")
ROW = "Web.TemplatesInterface.v1_0.Touch.WidgetsInterface.DescriptiveRowItemElement"
SQUARE = "Web.TemplatesInterface.v1_0.Touch.WidgetsInterface.SquareHorizontalItemElement"
SHOVELERS = tuple(f"Web.TemplatesInterface.v1_0.Touch.WidgetsInterface.{n}" for n in (
    "VisualShovelerWidgetElement", "FeaturedShovelerWidgetElement", "DescriptiveShowcaseWidgetElement"))
GATEWAY_DEADLINE = 30         # seconds for the gateway part of one resolve (tickets, /dl, retries)
MATERIALIZE_DEADLINE = 240    # seconds for downloading, decrypting and checking one song
META_TTL, SEARCH_TTL, META_MAX = 180, 60, 500  # CONFIG.cacheTtlMs / cacheMaxEntries
CONFIG_TTL = 1800             # how long one anonymous web-player config is reused
SEARCH_MAX, QUERY_MAX = 15, 200                # CONFIG.maxResults
_TIMEOUT = (4, 10)
_DEADLINE_S = 20              # one metadata body
_BODY_MAX = 4 * 1024 * 1024
_JSON_DEPTH, _JSON_NODES = 40, 200_000   # the whole answer; the extension's searches stop at depth 20
_WALK_DEPTH = 24
_SCHEMA_MAX, _SCHEMAS_MAX = 512 * 1024, 50
_MOOV_MAX = 16 * 1024 * 1024
_TOP_BOXES_MAX = 10_000
_SLACK_S = 10                 # the most a file may differ from the song's catalog length
_SELF_SLACK_S = 0.5           # the decoded file against its own container's length
_MAX_SONG_S = 2 * 3600
_ATTEMPTS = 2                 # at most one more ticket/poll after a retryable gateway answer
_RETRY_SLEEP_MAX = 5
_DETERMINISTIC = re.compile(r"(TRACK_NOT_FOUND|TRACK_UNAVAILABLE|TRACK_NOT_AVAILABLE|QUALITY_UNAVAILABLE|"
                            r"QUALITY_NOT_AVAILABLE|CODEC_UNAVAILABLE)\Z")
_FIELD = re.compile(r"[\x21-\x7e]{1,512}")    # a config value: printable ASCII, no spaces or controls
_LANGUAGE = re.compile(r"[a-z]{2,3}(?:_[A-Z]{2})?")
_KEY = re.compile(r"[0-9a-fA-F]{32}")         # a 16-byte CENC key, hex

_SKILL_HOSTS = ("na.mesk.skill.music.a2z.com", "na.web.skill.music.a2z.com")
_ART_HOST = lambda host: host == "m.media-amazon.com"  # noqa: E731
CDN_HOST = audio.host_rule("cloudfront.net")             # the manifest's *.cloudfront.net permission
_CDN_HEADERS = {"User-Agent": USER_AGENT}


# ---------- errors (messages are fixed text plus public fields: safe to show) ----------

class AmazonError(SourceUnavailable):
    """Amazon Music can't give this song right now; `reason` says why (machine word)."""
    code = "source_unavailable"

    def __init__(self, message, reason="", status=0, retry_after=0, retry_mode=""):
        super().__init__(message)
        self.reason = reason or self.code
        self.status = status
        self.retry_after = retry_after
        self.retry_mode = retry_mode


class ConnectionNeeded(AmazonError):
    """No usable signed session (reason: helper_missing, not_connected, expired, invalid): the owner has to Connect."""
    code = "connection_required"


class VerificationNeeded(ConnectionNeeded):
    """The gateway wants this session verified again: Connect again."""
    code = "verification_required"


class StreamRefused(AmazonError):
    """What the gateway or the CDN gave isn't the song's full FLAC (reason: preview, descriptor, url, key, encrypted,
    unsupported_quality, not_flac, format, duration, quality, size, other_id, ...)."""
    code = "stream_refused"


class DependencyMissing(AmazonError):
    """The server lacks a local tool (FFmpeg) that Amazon's audio needs."""
    code = "dependency_missing"


def _from_host(e):
    """The AmazonError for an error the signed-session host raised (matched by its typed `code`), or None."""
    code = getattr(e, "code", None)
    if not isinstance(code, str) or not hasattr(e, "provider"):
        return None
    reason = getattr(e, "reason", "") or ""
    if code == "verification_required":
        return VerificationNeeded("Amazon Music asks to verify the connection: Connect again", reason="verify")
    if code == "connection_required":
        return ConnectionNeeded("Amazon Music isn't connected: Connect first", reason=reason or "not_connected")
    if code in ("gateway_error", "provider_unavailable"):
        status = getattr(e, "status", 0) or 0
        gateway = getattr(e, "gateway_code", "") or ""
        what = "Amazon Music is unavailable right now" if code == "provider_unavailable" else \
            "Amazon Music's gateway refused"
        err = AmazonError(f"{what}: HTTP {status}" + (f" {gateway}" if gateway else ""),
                          reason=gateway.lower() or ("rate_limited" if status == 429 else f"http_{status}"),
                          status=status, retry_after=_seconds(getattr(e, "retry_after", 0)),
                          retry_mode=getattr(e, "retry_mode", "") or "")
        err.gateway_code = gateway
        err.retryable = bool(getattr(e, "retryable", False))
        return err
    messages = {"cancelled": "Amazon Music request cancelled", "deadline_exceeded": "Amazon Music didn't answer in time",
                "superseded": "Amazon Music's connection was cleared during the request",
                "network_error": "Amazon Music's gateway is unreachable",
                "protocol_error": "Amazon Music's gateway answer is unreadable",
                "request_refused": "Reef refused the Amazon Music request",
                "unknown_provider": "Amazon Music has no signed-session scope",
                "store_error": "Amazon Music's connection record can't be read"}
    return AmazonError(messages.get(code, "Amazon Music's signed request failed"),
                       reason={"deadline_exceeded": "deadline"}.get(code, code))


def _from_audio(e):
    """The AmazonError for a gateway_audio error (its reason kept; never the tool's argv or output)."""
    if isinstance(e, audio.ToolMissing):
        return DependencyMissing(str(e), reason="ffmpeg_missing")
    if isinstance(e, audio.Superseded):
        return AmazonError("Amazon Music's song was dropped while it was being prepared", reason="superseded")
    if isinstance(e, audio.Cancelled):
        return AmazonError("Amazon Music request cancelled", reason="cancelled")
    if isinstance(e, audio.DeadlineExceeded):
        return AmazonError("Amazon Music's song took too long to prepare", reason="deadline")
    if isinstance(e, audio.Refused):
        return StreamRefused(f"Amazon Music's audio was refused: {e}", reason=e.reason)
    if isinstance(e, audio.FetchFailed):
        return AmazonError(f"Amazon Music's CDN failed: {e}", reason=e.reason)
    if isinstance(e, audio.ToolFailed):
        return StreamRefused("Amazon Music's audio doesn't decrypt and decode whole", reason="not_flac")
    return AmazonError(f"Amazon Music's song couldn't be prepared: {e}", reason=getattr(e, "reason", "") or "audio")


# ---------- numbers, text and JSON (fail closed: no bools, NaN, huge or negative values) ----------

def _int(value, lo=1, hi=10 ** 12):
    if isinstance(value, bool) or not isinstance(value, int) or not lo <= value <= hi:
        return None
    return value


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


def _bounded(data, depth_max=_JSON_DEPTH, nodes_max=_JSON_NODES):
    """True while `data` nests at most `depth_max` deep with at most `nodes_max` values (no recursion)."""
    stack, count = [(data, 0)], 0
    while stack:
        value, depth = stack.pop()
        count += 1
        if count > nodes_max or depth > depth_max:
            return False
        if isinstance(value, dict):
            stack.extend((v, depth + 1) for v in value.values())
        elif isinstance(value, list):
            stack.extend((v, depth + 1) for v in value)
    return True


def _loads(body, depth_max=_JSON_DEPTH, nodes_max=_JSON_NODES):
    def constant(name):
        raise ValueError(name)
    try:
        data = json.loads(body, parse_constant=constant)
    except (ValueError, TypeError, RecursionError):  # also an over-long integer literal (int max str digits)
        return None
    return data if _bounded(data, depth_max, nodes_max) else None


def is_asin(value):
    return isinstance(value, str) and bool(ASIN.fullmatch(value))


def ticket_hash(asin):
    """signedTicket's resource_hash: sha256 of "amazeamazeamaze:track:<asin lower-cased>" (hex)."""
    return hashlib.sha256(f"{TICKET_PROVIDER}:track:{asin.lower()}".encode()).hexdigest()


def text_value(value, depth=0):
    """textValue: a string, a number, or an object's text / defaultValue / observer.defaultValue. A number is text only
    while finite and at most 10**15 in size; a huge integer (JSON allows hundreds of digits), NaN or an infinity is no
    text, so its row or record goes without it."""
    if depth > 4 or value is None or isinstance(value, bool):
        return ""
    if isinstance(value, str):
        return value.strip()[:500]
    if isinstance(value, int):
        return str(value) if -10 ** 15 <= value <= 10 ** 15 else ""
    if isinstance(value, float):
        return str(value) if math.isfinite(value) and abs(value) <= 1e15 else ""
    if isinstance(value, dict):
        if isinstance(value.get("text"), str) and value["text"]:
            return value["text"].strip()[:500]
        for inner in (value.get("defaultValue"), (value.get("observer") or {}).get("defaultValue")
                      if isinstance(value.get("observer"), dict) else None):
            got = text_value(inner, depth + 1)
            if got:
                return got
    return ""


def _looks_like_url(text):
    return bool(re.match(r"(?:https?:)?//|www\.", text, re.I))


def art_url(value):
    """fixImageUrl for an image on m.media-amazon.com/images/I/ (its size token removed: the source asset), else ""."""
    url = audio.checked_url(value, _ART_HOST)
    if not url or "?" in url:
        return ""
    path = urlsplit(url).path
    path = re.sub(r"\._[^./]+_\.", ".", path, count=1)
    if not re.fullmatch(r"/images/I/[A-Za-z0-9+%_-]{5,64}\.(?:jpg|jpeg|png)", path):
        return ""
    return "https://m.media-amazon.com" + path


def deeplink_track(deeplink):
    """extractAmazonDeeplinkInfo for a song: the ASIN of /albums/<album>?trackAsin=<ASIN> ("track") or /tracks/<ASIN>
    ("tracks"), exactly as Amazon writes it (relative, or on music.amazon.com); (kind, asin, album) or None."""
    if not isinstance(deeplink, str) or len(deeplink) > 2048:
        return None
    try:
        u = urlsplit(deeplink)
    except ValueError:
        return None
    if (u.scheme or u.netloc) and not (u.scheme == "https" and u.netloc == "music.amazon.com"):
        return None
    parts = [p for p in u.path.split("/") if p]
    if len(parts) < 2:
        return None
    kind = parts[0].lower()
    if kind == "albums":
        query = dict(parse_qsl(u.query, keep_blank_values=True))
        asin = query.get("trackAsin")
        if is_asin(asin):
            return "track", asin, parts[1] if is_asin(parts[1]) else ""
        return None
    if kind == "tracks" and len(parts) == 2 and is_asin(parts[1]):
        return "tracks", parts[1], ""
    return None


def _schema_asin(value, kind="tracks"):
    """schemaObjectId: the ASIN in a schema.org @id/url's /<kind>/<ASIN> path, or ""."""
    m = re.search(rf"/{kind}/(B[0-9A-Z]{{9}})(?=[/?#]|\Z)", value if isinstance(value, str) else "")
    return m.group(1) if m else ""


def _mmss(value):
    """parseDurationMMSS: "03:24" or "1:02:03" -> seconds."""
    m = re.fullmatch(r"(?:([0-9]{1,2}):)?([0-9]{1,3}):([0-5][0-9])", text_value(value))
    if not m:
        return None
    return int(m.group(1) or 0) * 3600 + int(m.group(2)) * 60 + int(m.group(3)) or None


def _iso(value):
    """parseDurationISO: PT3M24S -> seconds."""
    m = re.fullmatch(r"PT(?:([0-9]{1,3})H)?(?:([0-9]{1,4})M)?(?:([0-9]{1,6})(?:\.[0-9]{1,6})?S)?",
                     value if isinstance(value, str) else "")
    if not m or not any(m.groups()):
        return None
    return int(m.group(1) or 0) * 3600 + int(m.group(2) or 0) * 60 + int(m.group(3) or 0) or None


# ---------- metadata parsers (parseSearchResults / parseTrackFromResponse) ----------

def _walk(data):
    """Every dict in `data` to _WALK_DEPTH (the extension's findAllByInterface stops at 20), in document order."""
    stack = [(data, 0)]
    while stack:
        value, depth = stack.pop()
        if depth > _WALK_DEPTH:
            continue
        if isinstance(value, dict):
            yield value
            stack.extend((v, depth + 1) for v in reversed(list(value.values())) if isinstance(v, (dict, list)))
        elif isinstance(value, list):
            stack.extend((v, depth + 1) for v in reversed(value) if isinstance(v, (dict, list)))


def _explicit(item):
    """amazonItemIsExplicit: "[Explicit]" in the title, an "E" tag or an explicit aria label."""
    if re.search(r"\[explicit\]", text_value(item.get("primaryText")), re.I):
        return True
    for d in _walk(item):
        tags = d.get("tags")
        if isinstance(tags, list) and any(isinstance(t, str) and t.upper() == "E" for t in tags):
            return True
        aria = d.get("explicitAriaLabel")
        if isinstance(aria, str) and "explicit" in aria.lower():
            return True
    return False


def _row(item):
    """One widget row as a song: {id, title, artist, duration, art, album_id, explicit}, or None when its links
    don't name exactly one song ASIN."""
    links = []
    for key in ("primaryTextLink", "primaryLink"):
        link = item.get(key)
        if isinstance(link, dict):
            got = deeplink_track(link.get("deeplink"))
            if got:
                links.append(got)
    if not links or len({asin for _, asin, _ in links}) != 1:
        return None
    _, asin, album = links[0]
    title = text_value(item.get("primaryText"))
    if not title or _looks_like_url(title):
        return None
    artist = ""
    for key in ("secondaryText1", "secondaryText2", "secondaryText"):
        artist = text_value(item.get(key))
        if artist and not _looks_like_url(artist):
            break
        artist = ""
    duration = _mmss(item.get("secondaryText3")) or _mmss(item.get("duration"))
    return {"id": asin, "title": title, "artist": artist[:500], "duration": duration,
            "art": art_url(item.get("image")), "album_id": album, "explicit": _explicit(item)}


def parse_search(data):
    """parseSearchResults(data, "songs"): song rows inside the result shovelers, in order, without repeats."""
    if not isinstance(data, dict) or not isinstance(data.get("methods"), list):
        raise AmazonError("Amazon Music's search answer has no methods", reason="malformed")
    out, seen = [], set()
    for widget in _walk(data):
        if widget.get("interface") not in SHOVELERS or not isinstance(widget.get("items"), list):
            continue
        for item in widget["items"][:200]:
            if not isinstance(item, dict) or item.get("interface") not in (ROW, SQUARE):
                continue
            row = _row(item)
            if row and row["id"] not in seen:
                seen.add(row["id"])
                out.append({**row, "album": "", "isrc": ""})
    return out


def _schemas(data):
    """The page's schema.org JSON-LD: every `innerHTML` string that parses (bounded) as a JSON object or list of
    objects carrying an @type (what _extractSchemaAtPosition reads out of the raw answer)."""
    out = []
    for d in _walk(data):
        raw = d.get("innerHTML")
        if not isinstance(raw, str) or '"@type"' not in raw or len(raw) > _SCHEMA_MAX:
            continue
        parsed = _loads(raw, depth_max=12, nodes_max=20_000)
        for obj in parsed if isinstance(parsed, list) else [parsed]:
            if isinstance(obj, dict) and isinstance(obj.get("@type"), str):
                out.append(obj)
                if len(out) >= _SCHEMAS_MAX:
                    return out
    return out


def _recording_asin(rec):
    return _schema_asin(rec.get("@id")) or _schema_asin(rec.get("url"))


def parse_track(data, asin):
    """The song `asin` from its /tracks/<ASIN> showHome page: {id, title, artist, album, art, duration, isrc,
    explicit}. Only rows and schema.org records that name this very ASIN count; the page's header (often the album's)
    never becomes the song's title or artist. Raises AmazonError: not_found when nothing on the page is this song,
    other_id when the page is about another ASIN."""
    if not isinstance(data, dict) or not isinstance(data.get("methods"), list):
        raise AmazonError("Amazon Music's answer has no methods", reason="malformed")
    rows, others = [], set()
    for d in _walk(data):
        if d.get("interface") in (ROW, SQUARE):
            row = _row(d)
            if row and row["id"] == asin:
                rows.append(row)
            elif row:
                others.add(row["id"])
    recording = album = None
    for s in _schemas(data):
        if s["@type"] == "MusicRecording":
            got = _recording_asin(s)
            if got == asin and recording is None:
                recording = s
            elif got:
                others.add(got)
        elif s["@type"] == "MusicAlbum" and isinstance(s.get("track"), list):
            for t in s["track"][:500]:
                got = _recording_asin(t) if isinstance(t, dict) else ""
                if got == asin and album is None:
                    album, recording = s, recording or t
                elif got:
                    others.add(got)
    if not rows and recording is None:
        if others:
            raise AmazonError("Amazon Music's page is about another song", reason="other_id")
        raise AmazonError("Amazon Music has no such song", reason="not_found")
    row = rows[0] if rows else {}
    rec = recording or {}
    by = rec.get("byArtist") if isinstance(rec.get("byArtist"), dict) else {}
    title = row.get("title") or text_value(rec.get("name"))
    if not title or _looks_like_url(title):
        raise AmazonError("Amazon Music's song has no title", reason="malformed")
    isrc = _text(rec.get("isrcCode"), 20).upper()
    art = row.get("art") or art_url(rec.get("image"))
    if not art and album is not None:
        art = art_url(album.get("image")) or _header_art(data)
    explicit = row.get("explicit", False) or bool(re.search(r"\[explicit\]", title, re.I)) or \
        rec.get("isFamilyFriendly") is False
    return {"id": asin, "title": title, "artist": row.get("artist") or text_value(by.get("name")),
            "album": text_value(album.get("name")) if album else "", "art": art,
            "duration": row.get("duration") or _iso(rec.get("duration")), "isrc": isrc if ISRC.fullmatch(isrc) else "",
            "explicit": explicit}


def _header_art(data):
    """The page's headerImage, else backgroundImage (what parseTrackFromResponse takes as the cover), for a song
    whose album the page's schema lists it in."""
    for key in ("headerImage", "backgroundImage"):
        for d in _walk(data):
            url = art_url(d.get(key))
            if url:
                return url
    return ""


def normalize_codec(codec):
    """normalizeAudioCodec: lower case, without a ".profile" part; ec-3 -> eac3, ac-4 -> ac4; empty -> flac."""
    c = _text(codec, 40).lower().split(".")[0]
    return {"ec-3": "eac3", "ac-4": "ac4"}.get(c, c or "flac")


def parse_download(payload, asin):
    """{url, key (16 bytes as lower-case hex, or None), sample_rate, bit_depth} from a /dl/amazeamazeamaze answer.
    Raises StreamRefused for an empty, foreign, preview, non-FLAC or malformed answer and for a URL off the CDN."""
    if isinstance(payload, list):
        if not payload or not isinstance(payload[0], dict):
            raise StreamRefused("Amazon Music's gateway gave no download", reason="descriptor")
        payload = payload[0]
    if not isinstance(payload, dict) or not isinstance(payload.get("audio"), dict):
        raise StreamRefused("Amazon Music's gateway gave no audio", reason="descriptor")
    a = payload["audio"]
    meta = payload.get("meta") if isinstance(payload.get("meta"), dict) else {}
    for where in (payload, meta, a):
        if where.get("asin") is not None and where.get("asin") != asin:
            raise StreamRefused("Amazon Music's download is for another song", reason="other_id")
        if any(where.get(k) for k in ("preview", "isPreview", "is_preview")):
            raise StreamRefused("Amazon Music gave only a preview", reason="preview")
    codec = normalize_codec(a.get("codec"))
    if codec != "flac":
        raise StreamRefused(f"Reef plays Amazon Music only as FLAC, not {codec[:12]}", reason="unsupported_quality")
    key = a.get("key")
    if key is None or (isinstance(key, str) and not key.strip()):
        key = None
    elif isinstance(key, str) and _KEY.fullmatch(key.strip()):
        key = key.strip().lower()
    else:
        raise StreamRefused("Amazon Music's decryption key isn't a 16-byte CENC key", reason="key")
    claims = {"sample_rate": _claim(a, ("sampleRate",), 1_000_000),
              "bit_depth": _claim(a, ("bitDepth", "bitsPerSample"), 64)}
    url = audio.checked_url(a.get("url"), CDN_HOST)
    if not url:
        raise StreamRefused("Amazon Music's audio isn't on its CDN", reason="url")
    return {"url": url, "key": key, **claims}


def _claim(a, fields, hi):
    """One quality claim from its alias fields: each present one a plain integer 1..hi (null or the integer 0 means
    unknown; false, true, a float, a string, a huge or negative number is malformed) and every given alias the same
    number. None when none gives one. Raises StreamRefused (descriptor)."""
    given = set()
    for f in fields:
        value = a.get(f)
        if value is None or (type(value) is int and value == 0):
            continue
        if _int(value, 1, hi) is None:
            raise StreamRefused("Amazon Music's audio description is malformed", reason="descriptor")
        given.add(value)
    if len(given) > 1:
        raise StreamRefused("Amazon Music's audio description contradicts itself", reason="descriptor")
    return given.pop() if given else None


def full_length(actual, expected):
    """The file is the song: within the catalog's whole-second rounding plus a little (at most _SLACK_S) of its
    length. A ~30 s file of a longer song is a preview; a 1 s file of a 5 s song is not the song."""
    if not actual or not expected:
        return False, "duration"
    if abs(actual - expected) <= min(_SLACK_S, 1.5 + 0.03 * expected):
        return True, ""
    return False, "preview" if actual <= 35 and expected > 45 else "duration"


# ---------- the downloaded file's container ----------

_TOP = {b"ftyp", b"styp", b"free", b"skip", b"mdat", b"moov", b"moof", b"mfra", b"sidx", b"uuid", b"pssh", b"meta",
        b"prft", b"emsg"}


def _boxes_in(data, start, end):
    """(type, payload start, end) of the boxes directly in data[start:end] (gateway_audio's checked walk)."""
    return [(k, s, e) for k, s, e, d in audio.mp4_boxes(data, start, end) if d == 0]


def _one(data, start, end, kind):
    found = [(s, e) for k, s, e in _boxes_in(data, start, end) if k == kind]
    if len(found) != 1:
        raise StreamRefused("Amazon Music's media isn't one FLAC audio track", reason="format")
    return found[0]


def inspect_media(path):
    """What the downloaded file is: {"kind": "flac"} for a raw FLAC stream, or {"kind": "mp4", "encrypted": bool,
    "duration": seconds or None} for an MP4 whose moov holds exactly one sound track with one sample entry, FLAC
    ("fLaC") or CENC-protected FLAC ("enca" + sinf: frma fLaC, schm "cenc", a protected tenc). Anything else (another
    codec, another scheme such as cbcs, more tracks, a malformed box) raises StreamRefused."""
    size = os.path.getsize(path)
    with open(path, "rb") as f:
        head = f.read(64)
        if head[:4] == b"fLaC":
            return {"kind": "flac"}
        pos, kinds, moov = 0, [], None
        while pos < size:
            f.seek(pos)
            hdr = f.read(16)
            if len(hdr) < 8:
                raise StreamRefused("Amazon Music's media has a truncated box", reason="format")
            box, kind, header = int.from_bytes(hdr[:4], "big"), hdr[4:8], 8
            if box == 1:
                if len(hdr) < 16:
                    raise StreamRefused("Amazon Music's media has a truncated box", reason="format")
                box, header = int.from_bytes(hdr[8:16], "big"), 16
            elif box == 0:
                box = size - pos
            if box < header or pos + box > size or kind not in _TOP:
                raise StreamRefused("Amazon Music's media isn't an MP4 file Reef reads", reason="format")
            kinds.append(kind)
            if len(kinds) > _TOP_BOXES_MAX:
                raise StreamRefused("Amazon Music's media has too many boxes", reason="format")
            if kind == b"moov":
                if moov is not None or box > _MOOV_MAX:
                    raise StreamRefused("Amazon Music's media header is unusable", reason="format")
                f.seek(pos)
                moov = f.read(box)
            pos += box
    if not kinds or kinds[0] != b"ftyp" or moov is None or (b"mdat" not in kinds):
        raise StreamRefused("Amazon Music's media isn't an MP4 file", reason="format")
    try:
        return _inspect_moov(moov)
    except audio.Refused:
        raise StreamRefused("Amazon Music's media has a malformed box", reason="format") from None


def _inspect_moov(moov):
    (ms, me), = [(s, e) for k, s, e in _boxes_in(moov, 0, len(moov)) if k == b"moov"]
    trak = _one(moov, ms, me, b"trak")
    mdia = _one(moov, *trak, b"mdia")
    hdlr = _one(moov, *mdia, b"hdlr")
    if hdlr[1] - hdlr[0] < 12 or moov[hdlr[0] + 8:hdlr[0] + 12] != b"soun":
        raise StreamRefused("Amazon Music's media isn't one FLAC audio track", reason="format")
    mdhd = _one(moov, *mdia, b"mdhd")
    duration = _mdhd_seconds(moov[mdhd[0]:mdhd[1]])
    stsd = _one(moov, *_one(moov, *_one(moov, *mdia, b"minf"), b"stbl"), b"stsd")
    if stsd[1] - stsd[0] < 8 or int.from_bytes(moov[stsd[0] + 4:stsd[0] + 8], "big") != 1:
        raise StreamRefused("Amazon Music's media isn't one FLAC audio track", reason="format")
    entries = _boxes_in(moov, stsd[0] + 8, stsd[1])
    if len(entries) != 1 or entries[0][0] not in (b"fLaC", b"enca"):
        raise StreamRefused("Amazon Music's media isn't FLAC", reason="unsupported_quality")
    kind, es, ee = entries[0]
    if ee - es < 28:
        raise StreamRefused("Amazon Music's media isn't one FLAC audio track", reason="format")
    inner = _boxes_in(moov, es + 28, ee)
    if [k for k, _, _ in inner].count(b"dfLa") != 1:
        raise StreamRefused("Amazon Music's media isn't FLAC", reason="unsupported_quality")
    if kind == b"fLaC":
        if any(k == b"sinf" for k, _, _ in inner):
            raise StreamRefused("Amazon Music's media is protected in a way Reef doesn't read", reason="encrypted")
        return {"kind": "mp4", "encrypted": False, "duration": duration}
    sinf = _one(moov, es + 28, ee, b"sinf")
    frma = _one(moov, *sinf, b"frma")
    schm = _one(moov, *sinf, b"schm")
    if moov[frma[0]:frma[1]] != b"fLaC":
        raise StreamRefused("Amazon Music's protected media isn't FLAC", reason="unsupported_quality")
    if schm[1] - schm[0] < 12 or moov[schm[0] + 4:schm[0] + 8] != b"cenc":
        raise StreamRefused("Amazon Music's media uses a protection scheme Reef doesn't decrypt", reason="encrypted")
    tenc = _one(moov, *_one(moov, *sinf, b"schi"), b"tenc")
    t = moov[tenc[0]:tenc[1]]
    if len(t) < 24 or t[6] != 1 or t[7] not in (8, 16):  # default_isProtected, default_Per_Sample_IV_Size
        raise StreamRefused("Amazon Music's protection header isn't CENC Reef decrypts", reason="encrypted")
    return {"kind": "mp4", "encrypted": True, "duration": duration}


def _mdhd_seconds(b):
    if len(b) < 24:
        raise StreamRefused("Amazon Music's media header is malformed", reason="format")
    if b[0] == 1:
        if len(b) < 36:
            raise StreamRefused("Amazon Music's media header is malformed", reason="format")
        scale, length = int.from_bytes(b[20:24], "big"), int.from_bytes(b[24:32], "big")
    else:
        scale, length = int.from_bytes(b[12:16], "big"), int.from_bytes(b[16:20], "big")
    if not scale:
        raise StreamRefused("Amazon Music's media header is malformed", reason="format")
    if length in (0, 0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF):  # unknown (a fragmented file): the decode decides
        return None
    return length / scale


def decode_argv(ffmpeg, src, dst, fmt, key, limits):
    """The one fixed FFmpeg run: (decrypt and) decode the local file's one audio stream and encode it losslessly as a
    FLAC file, stopping at the first error. The key, when there is one, is only this option's value."""
    argv = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-xerror", "-protocol_whitelist", "file"]
    if key:
        argv += ["-decryption_key", key]
    return argv + ["-f", fmt, "-i", "file:" + src, "-map", "0:a:0", "-vn", "-sn", "-dn", "-map_metadata", "-1",
                   "-c:a", "flac", "-threads", "2", "-fs", str(limits.max_output_bytes + 1), "-f", "flac", "-y",
                   "file:" + dst]


# ---------- the source ----------

class _Op:
    """One call's cancel event and deadline, shared by its gateway requests and waits."""

    def __init__(self, cancel=None, deadline_s=GATEWAY_DEADLINE, monotonic=time.monotonic):
        self.cancel = cancel
        self._monotonic = monotonic
        self.deadline = monotonic() + deadline_s

    def remaining(self):
        return self.deadline - self._monotonic()


class Amazon(Source):
    key = "am"
    name = "Amazon Music"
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
        self._config = None    # (anonymous web-player config, monotonic time); never logged or returned
        self._abort = threading.Event()  # set by clear(): in-flight work stops at its next check

    # ---------- state ----------

    def enabled(self):
        return FLAG in settings.SCHEMA and bool(settings.get(FLAG))

    def describe(self):
        return {**super().describe(), "catalog_only": False, "playback": "direct", "requires_connection": True}

    def _require_enabled(self):
        if not self.enabled():
            raise AmazonError("Amazon Music is off", reason="off")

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
            raise AmazonError("Amazon Music's song was dropped while it was being prepared", reason="superseded")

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

    # ---------- public web endpoints ----------

    def _post(self, url, body, headers, budget):
        """One bounded POST: (status, body bytes). No redirect is followed (none of these endpoints redirects)."""
        try:
            budget.check()
            with self._http().post(url, data=body, headers=headers, timeout=budget.timeout(_TIMEOUT), stream=True,
                                   allow_redirects=False) as r:
                if r.status_code != 200:
                    return r.status_code, b""
                length = audio.content_length(r.headers)
                if length is not None and length > _BODY_MAX:
                    raise audio.Refused("Amazon Music's answer is too large", "size")
                out = bytearray()
                started = time.monotonic()
                for chunk in r.iter_content(64 * 1024):
                    out += chunk
                    if len(out) > _BODY_MAX:
                        raise audio.Refused("Amazon Music's answer is too large", "size")
                    if time.monotonic() - started > _DEADLINE_S:
                        raise audio.DeadlineExceeded("Amazon Music's answer is too slow")
                    budget.check()
                return 200, bytes(out)
        except (requests.ConnectionError, requests.Timeout, requests.exceptions.ChunkedEncodingError) as e:
            raise audio.FetchFailed(f"Amazon Music is unreachable ({type(e).__name__})", "network") from None
        except requests.RequestException as e:
            raise audio.FetchFailed(f"Amazon Music's request failed ({type(e).__name__})", "network") from None

    def _web_config(self, snap, budget, fresh=False):
        """initSession: the anonymous public web-player config (deviceId, sessionId, CSRF triple), reused CONFIG_TTL.
        A config without them is a typed failure; nothing random stands in."""
        with self._lock:
            hit = self._config
        if hit and not fresh and time.monotonic() - hit[1] < CONFIG_TTL:
            return hit[0]
        status, body = self._post(CONFIG_URL, None, {"User-Agent": USER_AGENT, "Accept": "application/json"}, budget)
        if status == 429:
            raise AmazonError("Amazon Music is rate limiting", reason="rate_limited", status=429)
        if status != 200:
            raise AmazonError(f"Amazon Music's web config answered {status}", reason="config_unavailable",
                              status=status)
        data = _loads(body, depth_max=8, nodes_max=2000)
        csrf = data.get("csrf") if isinstance(data, dict) else None
        fields = {"deviceId": data.get("deviceId") if isinstance(data, dict) else None,
                  "sessionId": data.get("sessionId") if isinstance(data, dict) else None,
                  "csrfToken": csrf.get("token") if isinstance(csrf, dict) else None,
                  "csrfTs": csrf.get("ts") if isinstance(csrf, dict) else None,
                  "csrfRnd": csrf.get("rnd") if isinstance(csrf, dict) else None}
        for k in ("csrfTs", "csrfRnd"):
            if isinstance(fields[k], int) and not isinstance(fields[k], bool) and 0 < fields[k] < 10 ** 15:
                fields[k] = str(fields[k])
        if not all(isinstance(v, str) and _FIELD.fullmatch(v) for v in fields.values()):
            raise AmazonError("Amazon Music's public web config is unusable", reason="config_unavailable")
        version, language, territory = data.get("version"), data.get("displayLanguage"), data.get("musicTerritory")
        cfg = {**fields,
               "version": version if isinstance(version, str) and _FIELD.fullmatch(version) else APP_VERSION,
               "displayLanguage": language if isinstance(language, str) and _LANGUAGE.fullmatch(language) else "en_US",
               "musicTerritory": territory if isinstance(territory, str) and re.fullmatch(r"[A-Z]{2}", territory)
               else TERRITORY}
        with self._lock:
            if self._stale(snap):
                raise AmazonError("Amazon Music's request was dropped", reason="superseded")
            self._config = (cfg, time.monotonic())
        return cfg

    @staticmethod
    def _headers(cfg, page_url):
        """buildHeaders: the JSON the skill endpoints read from the body (anonymous: an empty accessToken)."""
        csrf = json.dumps({"interface": "CSRFInterface.v1_0.CSRFHeaderElement", "token": cfg["csrfToken"],
                           "timestamp": cfg["csrfTs"], "rndNonce": cfg["csrfRnd"]})
        auth = json.dumps({"interface": "ClientAuthenticationInterface.v1_0.ClientTokenElement", "accessToken": ""})
        now = str(int(time.time() * 1000))
        return json.dumps({
            "x-amzn-authentication": auth, "x-amzn-device-model": DEVICE_MODEL, "x-amzn-device-width": "1920",
            "x-amzn-device-family": DEVICE_FAMILY, "x-amzn-device-id": cfg["deviceId"],
            "x-amzn-user-agent": USER_AGENT, "x-amzn-session-id": cfg["sessionId"], "x-amzn-device-height": "1080",
            "x-amzn-request-id": f"{secrets.token_hex(8)}-{now}", "x-amzn-device-language": cfg["displayLanguage"],
            "x-amzn-currency-of-preference": "USD", "x-amzn-os-version": "1.0",
            "x-amzn-application-version": cfg["version"], "x-amzn-device-time-zone": "UTC", "x-amzn-timestamp": now,
            "x-amzn-csrf": csrf, "x-amzn-music-domain": "music.amazon.com", "x-amzn-referer": "",
            "x-amzn-affiliate-tags": "", "x-amzn-ref-marker": "", "x-amzn-page-url": page_url,
            "x-amzn-weblab-id-overrides": "", "x-amzn-video-player-token": "", "x-amzn-feature-flags": "",
            "x-amzn-has-profile-id": "", "x-amzn-age-band": ""})

    def _skill(self, endpoint, body_of, page_url, snap):
        """One skill call (showSearch / showHome / displayCatalogTrack) with the pinned body: mesk first, the web
        endpoint once when mesk is unreachable or answers 5xx; a refused answer gets one fresh config (refreshSession)
        and one more try."""
        budget = audio.Budget(_DEADLINE_S + 20)
        headers = {"Content-Type": "text/plain;charset=UTF-8", "User-Agent": USER_AGENT, "Origin": MUSIC,
                   "Referer": page_url}
        try:
            status = 0
            for attempt in range(2):
                cfg = self._web_config(snap, budget, fresh=attempt > 0)
                body = json.dumps(body_of(self._headers(cfg, page_url)))
                for base in (SKILL, SKILL_WEB):
                    try:
                        status, raw = self._post(f"{base}/{endpoint}", body.encode(), headers, budget)
                    except audio.FetchFailed as e:
                        if base == SKILL_WEB or e.reason != "network":
                            raise
                        continue
                    if status < 500:
                        break
                if status == 200:
                    data = _loads(raw)
                    if not isinstance(data, dict):
                        raise AmazonError("Amazon Music's answer isn't JSON", reason="malformed")
                    return data
                if status >= 500 or status == 404:
                    break
        except audio.AudioError as e:
            raise AmazonError(f"Amazon Music's catalog failed: {e}", reason=e.reason) from None
        if status == 429:
            raise AmazonError("Amazon Music is rate limiting", reason="rate_limited", status=429)
        if status == 404:
            raise AmazonError("Amazon Music has no such song", reason="not_found", status=404)
        raise AmazonError(f"Amazon Music's catalog answered {status}", reason=f"http_{status}", status=status)

    @staticmethod
    def _put(table, key, value):
        if len(table) >= META_MAX:
            table.pop(next(iter(table)))
        table[key] = (value, time.monotonic())

    def _remember(self, native_id, meta, snap):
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
            if not stale:  # its rows aren't the songs' pages: track() still looks each song up by its ASIN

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
            page = f"{MUSIC}/search/{quote(q, safe='')}"
            data = self._skill("showSearch", lambda h: {
                "filter": json.dumps({"IsLibrary": ["false"]}),
                "keyword": json.dumps({"interface": "Web.TemplatesInterface.v1_0.Touch.SearchTemplateInterface."
                                                    "SearchKeywordClientInformation", "keyword": q}),
                "suggestedKeyword": q, "userHash": json.dumps({"level": "LIBRARY_MEMBER"}), "headers": h}, page, snap)
            metas = parse_search(data)[:limit]
            self._fence(snap)
            self._remember_search((q.lower(), limit), metas, snap)
        return [self._track(m) for m in metas]

    def _track(self, meta):
        t = {"id": self.track_id(meta["id"]), "title": meta["title"], "channel": meta["artist"],
             "duration": round(meta["duration"] or 0), "source": self.key}  # 0: the row gives no length
        if meta["art"]:
            t["thumb"] = t["art"] = meta["art"]
        for k in ("album", "isrc"):
            if meta.get(k):
                t[k] = meta[k]
        if meta["explicit"]:
            t["explicit"] = True
        return t

    def track(self, native_id, fresh=False):
        """The song's metadata: remembered (META_TTL) or its showHome /tracks/<ASIN> page; when that page is a
        skeleton naming no song (not_found from the parser only), the same ASIN's cosmicTrack/displayCatalogTrack
        page once, as handleTrackUrl does. Raises AmazonError (off, bad id too)."""
        self._require_enabled()
        if not is_asin(native_id):
            raise AmazonError("Not an Amazon Music track ASIN", reason="bad_id")
        snap = self._snapshot()
        with self._lock:
            hit = self._meta.get(native_id)
        if hit and not fresh and time.monotonic() - hit[1] < META_TTL:
            return hit[0]
        deeplink = f"/tracks/{native_id}"
        data = self._skill("showHome", lambda h: {
            "deeplink": json.dumps({"interface": "DeeplinkInterface.v1_0.DeeplinkClientInformation",
                                    "deeplink": deeplink}), "headers": h}, MUSIC + deeplink, snap)
        try:
            meta = parse_track(data, native_id)
        except AmazonError as e:
            if e.reason != "not_found":
                raise
            self._fence(snap, native_id)
            data = self._skill(CATALOG_TRACK, lambda h: {
                "id": native_id, "userHash": json.dumps({"level": "LIBRARY_MEMBER"}), "headers": h},
                MUSIC + deeplink, snap)
            meta = parse_track(data, native_id)  # still this very ASIN: a regional page's is other_id
        self._fence(snap, native_id)
        if not self._remember(native_id, meta, snap):
            raise AmazonError("Amazon Music's song was dropped while it was being prepared", reason="superseded")
        return meta

    def info(self, native_id, hint=None):
        try:
            meta = self.track(native_id)
        except (AmazonError, requests.RequestException):
            return {}
        out = {"title": meta["title"], "artist": meta["artist"], "album": meta["album"], "art": meta["art"],
               "isrc": meta["isrc"]}
        if meta["duration"]:
            out["duration"] = round(meta["duration"])
        return out

    def art(self, native_id, size):
        try:
            url = self.track(native_id)["art"]
        except (AmazonError, requests.RequestException):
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
                        raise ConnectionNeeded("Amazon Music's signed-session helper isn't installed",
                                               reason="helper_missing") from None
                    self._host = signed_session.default_host()
        return self._host

    def _signed(self, op, snap, native_id, path, body, headers=None):
        """The decoded JSON of one signed POST; host errors become AmazonErrors. The fence is checked after the
        answer, so one that lands after clear()/forget() is never used."""
        self._fence(snap, native_id)
        left = op.remaining()
        if left <= 0:
            raise AmazonError("Amazon Music didn't answer in time", reason="deadline")
        try:
            data = self._signed_host().signed_json(PROVIDER, "POST", path, body=body, headers=headers,
                                                   cancel=op.cancel, deadline_s=min(left, 300))
        except AmazonError:
            raise
        except Exception as e:
            mapped = _from_host(e)
            if mapped is None:
                raise
            raise mapped from None
        self._fence(snap, native_id)
        if not isinstance(data, (dict, list)) or not _bounded(data, 12, 20_000):
            raise StreamRefused("Amazon Music's gateway answer isn't an object", reason="descriptor")
        return data

    def _ticket(self, op, snap, native_id):
        data = self._signed(op, snap, native_id, "/tickets", {"capability": "download_ticket",
                                                              "provider": TICKET_PROVIDER,
                                                              "resource_hash": ticket_hash(native_id)})
        ticket = data.get("ticket_id") or data.get("ticket") if isinstance(data, dict) else None
        if not isinstance(ticket, str) or not re.fullmatch(r"[A-Za-z0-9._~:+/=-]{1,512}", ticket.strip()):
            raise AmazonError("Amazon Music's gateway gave no download ticket", reason="ticket")
        return ticket.strip()

    def _download_info(self, op, snap, native_id):
        """callZarzMedia(asin, "flac") under the host's retry contract: a fresh ticket per attempt unless the gateway
        asks to poll the same one (operation.ticketID kept only for poll_existing); a deterministic absence is final."""
        ticket = None
        for attempt in range(_ATTEMPTS):
            try:
                if not ticket:
                    ticket = self._ticket(op, snap, native_id)
                payload = self._signed(op, snap, native_id, DL_PATH, {"asin": native_id, "codec": "flac"},
                                       headers={"X-Zarz-Ticket": ticket})
                return parse_download(payload, native_id)
            except StreamRefused:
                raise
            except AmazonError as e:
                if isinstance(e, ConnectionNeeded) or e.reason in ("cancelled", "deadline", "superseded", "off"):
                    raise
                code = getattr(e, "gateway_code", "") or ""
                if _DETERMINISTIC.fullmatch(code.upper()):
                    raise AmazonError("Amazon Music has no download for this song", reason="not_found",
                                      status=e.status) from None
                if e.retry_mode not in ("new_ticket", "poll_existing") or not getattr(e, "retryable", False) \
                        or attempt + 1 >= _ATTEMPTS:
                    raise
                if e.retry_mode != "poll_existing":
                    ticket = None
                self._wait(op, e.retry_after)
        raise AmazonError("Amazon Music gave no usable answer", reason="descriptor")  # pragma: no cover

    def _wait(self, op, seconds):
        delay = min(max(float(seconds or 0), 0.5), _RETRY_SLEEP_MAX)
        if delay >= op.remaining():
            raise AmazonError("Amazon Music asked to wait longer than this request may", reason="rate_limited",
                              retry_after=seconds)
        if op.cancel is not None and op.cancel.wait(delay):
            raise AmazonError("Amazon Music request cancelled", reason="cancelled")
        if op.cancel is None:
            time.sleep(delay)

    # ---------- streams ----------

    def resolve(self, native_id, turn=None, cancel=None):
        """A materialized FLAC file of the whole song (decrypted when the gateway gives a key). Raises AmazonError
        subclasses; never returns an empty or partial answer, never encrypted bytes."""
        self._require_enabled()
        snap = self._snapshot()  # before the metadata, so a forget(id) during that lookup fences this resolve too
        meta = self.track(native_id)
        if not meta["duration"]:
            raise StreamRefused("Amazon Music's catalog gives no length to check the song against", reason="duration")
        cancel = _Either(cancel, snap[2])
        info = self._download_info(_Op(cancel), snap, native_id)
        entry = self._materialize(native_id, meta, info, snap, cancel)
        logger.info(f"amazon asin={native_id} resolve=file encrypted={bool(info['key'])} "
                    f"bits={entry['bit_depth']} rate={entry['sample_rate']}")
        return entry

    def _materialize(self, native_id, meta, info, snap, cancel):
        ffmpeg, ffprobe = self._tool("ffmpeg"), self._tool("ffprobe")
        limits = self._limits
        budget = audio.Budget(MATERIALIZE_DEADLINE, cancel=cancel, fence=lambda: self._current(snap, native_id))
        src = out = None
        try:
            with audio.slot(budget):
                src, _size = audio.download_file(self._cdn_session(), info["url"], CDN_HOST, store=self._store,
                                                 budget=budget, limits=limits, suffix=".bin", headers=_CDN_HEADERS)
                media = inspect_media(src)
                if media["kind"] == "flac" or not media["encrypted"]:
                    if info["key"]:
                        raise StreamRefused("Amazon Music gave a key for media that isn't protected", reason="key")
                elif not info["key"]:
                    raise StreamRefused("Amazon Music's media is encrypted and no key came with it",
                                        reason="encrypted")
                out, fd = self._store.new_file(".flac")
                os.close(fd)
                fmt = "flac" if media["kind"] == "flac" else "mov"
                audio.run_tool(decode_argv(ffmpeg, src, out, fmt, info["key"], limits), budget=budget,
                               timeout_s=limits.tool_timeout_s, watch=out, watch_max=limits.max_output_bytes)
                self._store.discard(src)  # the encrypted bytes go as soon as they're decoded
                src = None
                probed = audio.probe(out, budget=budget, limits=limits, ffprobe=ffprobe)
            with open(out, "rb") as f:
                si = audio.flac_streaminfo(f.read(64))
            if os.stat(out).st_size > limits.max_output_bytes:
                raise StreamRefused("Amazon Music's audio is larger than allowed", reason="size")
            if probed["codec"] != "flac" or probed["format"] != "flac" or not si or not si["duration"]:
                raise StreamRefused("Amazon Music's decoded audio isn't FLAC", reason="not_flac")
            if abs(si["duration"] - probed["duration"]) > _SELF_SLACK_S or si["sample_rate"] != \
                    probed["sample_rate"] or si["channels"] != probed["channels"]:
                raise StreamRefused("Amazon Music's decoded audio disagrees with itself", reason="not_flac")
            if si["duration"] > _MAX_SONG_S:
                raise StreamRefused("Amazon Music's audio is longer than Reef materializes", reason="duration")
            if media.get("duration") and abs(si["duration"] - media["duration"]) > _SELF_SLACK_S:
                raise StreamRefused("Amazon Music's audio decoded shorter than its own header", reason="duration")
            ok, why = full_length(si["duration"], meta["duration"])
            if not ok:
                raise StreamRefused("Amazon Music's audio isn't the whole song", reason=why)
            if (info["bit_depth"] and info["bit_depth"] != si["bits"]) or (info["sample_rate"] and
                                                                         info["sample_rate"] != si["sample_rate"]):
                raise StreamRefused("Amazon Music's audio isn't what its gateway said it is", reason="quality")
            size = os.stat(out).st_size
            digest = audio.sha256_file(out, budget)
            budget.check()
            tag = self._store.publish(native_id, out, lambda: self._current(snap, native_id))
            published, out = out, None
        except audio.AudioError as e:
            raise _from_audio(e) from None
        finally:
            if src:
                self._store.discard(src)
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
        """Drop everything remembered (the web config too) and every materialized file; work in flight stops and
        keeps nothing."""
        with self._lock:
            self._epoch += 1
            self._gens.clear()
            self._meta.clear()
            self._searches.clear()
            self._config = None
            self._abort.set()
            self._abort = threading.Event()
        self._store.clear()

    def usable(self, native_id, entry):
        # Fails closed: reused only while on, for a canonical ASIN, and only a file that is still the live one.
        if not self.enabled() or not is_asin(native_id) or not isinstance(entry, dict):
            return False
        return entry.get("protocol") == "file" and audio.file_entry_ok(self._store, native_id, entry)

    def media_url(self, url, base=None, playlist=False):
        """The stream proxy's check (Source.media_url): `url` (resolved against `base`, for a redirect) on Amazon
        Music's CDN (CDN_HOST); None for anything else, for a playlist and while off. Its songs only ever play as
        materialized files, which usable() alone accepts."""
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


SOURCE = Amazon()
