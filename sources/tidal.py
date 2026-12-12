"""Tidal (`td`): song search, one song's tags and cover art from TIDAL's public web endpoints, and the song's own
full-length lossless audio. Off unless a `tidal_web` setting exists and is on.

In production the audio comes only from Reef's direct TIDAL client (sources/tidal_direct.py, through the default
connection service's `tidal_manifest`): the owner's linked TIDAL account, the official FULL, unprotected MPEG-DASH
manifest at the asked quality, materialized on the server as below. That needs TIDAL set up on this server and
linked from the iPhone app: nothing here starts a sign-in, so a missing one raises ConnectionNeeded (reason
setup_required, not_connected or expired). Every file made from a manifest is bound to the linked session's
generation, and stops being usable the moment that session is disconnected, replaced or refused by TIDAL. There is
no fallback: no quality step-down, no preview, no other service's audio, and never the old gateway.

The signed-gateway path below (tickets, /dl/tid) is kept only for injected offline fixture hosts that lack
`tidal_manifest`; the default host refuses every signed request, so no runtime path reaches it.

Ported to Python from the tidal-web extension 1.2.9 (registry `tidal-web`, sha256 48a65e8c...; signed appVersion
tidal-web@1.2.5; docs/sources/tidal.md), only what Reef's Source interface needs. Its JavaScript was read as data,
never run:

- metadata (getJSON/buildMetadataURL): GET https://tidal.com/v1/search/tracks and /v1/tracks/<id> with the
  countryCode/locale/deviceType query and the manifest's public web token in `x-tidal-token` (a public client token
  shipped in the extension's settings, not an owner credential). Fields as formatTrack reads them. Cover art is
  https://resources.tidal.com/images/<cover uuid as path>/1280x1280.jpg, the only track art size the extension uses.
- audio (fetchAPIDownloadInfo): a download ticket from POST /tickets {capability: "download_ticket", provider: "tid",
  resource_hash: sha256("tid:track:<bare id>")}, then POST /dl/tid {id, quality} with that ticket in X-Zarz-Ticket.
  The answer's data.manifest is base64: a BTS JSON manifest naming direct file URLs, or an MPEG-DASH MPD of an
  initialization segment and $Number$ media segments (SegmentTemplate + SegmentTimeline). No mirrors, no Atmos.

What plays: LOSSLESS (the default: CD FLAC, at most 16 bit / 48 kHz) and, when asked, HI_RES_LOSSLESS (FLAC over
16 bit), falling back to LOSSLESS only when the gateway confirms the higher tier isn't there (as the extension). A
direct BTS FLAC is handed to the streamer as its CDN URL after a bounded probe of its first bytes shows a FLAC
STREAMINFO whose rate, depth and length are the song's. AVPlayer can't play DASH, so a DASH answer is materialized
on the server (sources/gateway_audio.py): every segment fetched from Tidal's CDN with bounds, checked to be
unprotected FLAC-in-fMP4, decoded and re-encoded losslessly by the local FFmpeg into one real FLAC file, probed
(FFprobe and its own STREAMINFO) and only then handed on as a file entry. DASH is never handed on as a stream.
Every other quality (HIGH, LOW, DOLBY_ATMOS), an encrypted stream, a preview or anything whose length or quality
isn't the song's is refused with a typed error, never played as something else.

Every URL taken from an answer is checked against the hosts it must be on (https, default port, no userinfo, each
redirect hop checked first); the gateway's signed headers never go to the CDN. Logs carry the song id and a result
code, never a URL, a query, a ticket, a manifest or an answer body.
"""
import base64
import binascii
import hashlib
import json
import logging
import math
import os
import re
import threading
import time
import xml.parsers.expat
from http.cookiejar import DefaultCookiePolicy
from urllib.parse import quote

import requests

import config
import settings

from . import gateway_audio as audio
from .base import BROWSER_UA, Source
from .catalog_matching import SourceUnavailable

logger = logging.getLogger(__name__)

FLAG = "tidal_web"
PROVIDER = "td"               # the signed-session scope (tidal-web@1.2.5, as the manifest's signedSession pins it)
TICKET_PROVIDER = "tid"       # the provider word the extension's signedTicket() hashes and sends
DL_PATH = "/dl/tid"
API = "https://tidal.com/v1"
RESOURCES = "https://resources.tidal.com"
PUBLIC_TOKEN = "49YxDN9a2aFV6RTG"  # the manifest's `publicToken` default ("Public Web Token")
COUNTRY, LOCALE, DEVICE = "US", "en_US", "BROWSER"
ART_SIZE = "1280x1280"
DEFAULT_QUALITY = "LOSSLESS"
QUALITIES = ("LOSSLESS", "HI_RES_LOSSLESS")
FALLBACKS = {"HI_RES_LOSSLESS": ("HI_RES_LOSSLESS", "LOSSLESS"), "LOSSLESS": ("LOSSLESS",)}
TRACK_ID = re.compile(r"[1-9][0-9]{0,18}")   # fullmatch: ASCII digits only, no trailing newline
COVER = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
ISRC = re.compile(r"[A-Z]{2}[A-Z0-9]{3}[0-9]{7}")
GATEWAY_DEADLINE = 30         # seconds for the gateway part of one resolve (tickets, /dl/tid, retries)
MATERIALIZE_DEADLINE = 240    # seconds for fetching and converting one DASH song
META_TTL, SEARCH_TTL, META_MAX = 300, 60, 500  # the extension's metadataCacheTtlMs/searchCacheTtlMs/MaxEntries
SEARCH_MAX, QUERY_MAX = 50, 200
_TIMEOUT = (4, 10)
_DEADLINE_S = 20              # one metadata body
_API_MAX = 2 * 1024 * 1024
_MANIFEST_B64_MAX = 1536 * 1024
_MANIFEST_MAX = 1024 * 1024
_PROBE_BYTES = 64 * 1024
_SLACK_S = 10                 # validateDownloadedDuration: a file within 10 s of the song is the song
_TIMELINE_SLACK_S = 2         # the converted file against its own manifest's timeline
_MAX_SONG_S = 2 * 3600
_MAX_REDIRECTS = 3
_ATTEMPTS = 2                 # per quality: at most one more ticket/poll after a retryable gateway answer
_RETRY_SLEEP_MAX = 5
_DETERMINISTIC = re.compile(r"(TRACK_NOT_FOUND|TRACK_UNAVAILABLE|TRACK_NOT_AVAILABLE|QUALITY_UNAVAILABLE|"
                            r"QUALITY_NOT_AVAILABLE|CODEC_UNAVAILABLE)\Z")

_API_HOST = lambda host: host == "tidal.com"  # noqa: E731
_ART_HOST = lambda host: host == "resources.tidal.com"  # noqa: E731
CDN_HOST = audio.host_rule("audio.tidal.com", "manifest.tidal.com")  # the manifest's CDN permissions
_CDN_HEADERS = {"User-Agent": BROWSER_UA}
_API_HEADERS = {"User-Agent": BROWSER_UA, "Accept": "application/json", "x-tidal-token": PUBLIC_TOKEN}


# ---------- errors (messages are fixed text plus public fields: safe to show) ----------

class TidalError(SourceUnavailable):
    """Tidal can't give this song right now; `reason` says why (machine word)."""
    code = "source_unavailable"

    def __init__(self, message, reason="", status=0, retry_after=0, retry_mode=""):
        super().__init__(message)
        self.reason = reason or self.code
        self.status = status
        self.retry_after = retry_after
        self.retry_mode = retry_mode


class ConnectionNeeded(TidalError):
    """No usable signed session (reason: helper_missing, not_connected, expired, invalid): the owner has to Connect."""
    code = "connection_required"


class VerificationNeeded(ConnectionNeeded):
    """The gateway wants this session verified again: Connect again."""
    code = "verification_required"


class StreamRefused(TidalError):
    """What the gateway or the CDN gave isn't the song's full audio at the asked quality (reason: preview, quality,
    descriptor, manifest, url, encrypted, duration, not_flac, size, unsupported_quality, ...)."""
    code = "stream_refused"


class DependencyMissing(TidalError):
    """The server lacks a local tool (FFmpeg) that Tidal's DASH audio needs."""
    code = "dependency_missing"


def _from_host(e):
    """The TidalError for an error the signed-session host raised (matched by its typed `code`), or None."""
    code = getattr(e, "code", None)
    if not isinstance(code, str) or not hasattr(e, "provider"):
        return None
    reason = getattr(e, "reason", "") or ""
    if code == "verification_required":
        return VerificationNeeded("Tidal asks to verify the connection: Connect again", reason="verify")
    if code == "connection_required":
        return ConnectionNeeded("Tidal isn't connected: Connect first", reason=reason or "not_connected")
    if code in ("gateway_error", "provider_unavailable"):
        status = getattr(e, "status", 0) or 0
        gateway = getattr(e, "gateway_code", "") or ""
        what = "Tidal is unavailable right now" if code == "provider_unavailable" else "Tidal's gateway refused"
        err = TidalError(f"{what}: HTTP {status}" + (f" {gateway}" if gateway else ""),
                         reason=gateway.lower() or ("rate_limited" if status == 429 else f"http_{status}"),
                         status=status, retry_after=_seconds(getattr(e, "retry_after", 0)),
                         retry_mode=getattr(e, "retry_mode", "") or "")
        err.gateway_code = gateway
        err.retryable = bool(getattr(e, "retryable", False))
        return err
    messages = {"cancelled": "Tidal request cancelled", "deadline_exceeded": "Tidal didn't answer in time",
                "superseded": "Tidal's connection was cleared during the request",
                "network_error": "Tidal's gateway is unreachable",
                "protocol_error": "Tidal's gateway answer is unreadable",
                "request_refused": "Reef refused the Tidal request",
                "unknown_provider": "Tidal has no signed-session scope",
                "store_error": "Tidal's connection record can't be read"}
    return TidalError(messages.get(code, "Tidal's signed request failed"),
                      reason={"deadline_exceeded": "deadline"}.get(code, code))


def _from_audio(e):
    """The TidalError for a gateway_audio error (its reason kept)."""
    if isinstance(e, audio.ToolMissing):
        return DependencyMissing(str(e), reason="ffmpeg_missing")
    if isinstance(e, audio.Superseded):
        return TidalError("Tidal's song was dropped while it was being prepared", reason="superseded")
    if isinstance(e, audio.Cancelled):
        return TidalError("Tidal request cancelled", reason="cancelled")
    if isinstance(e, audio.DeadlineExceeded):
        return TidalError("Tidal's song took too long to prepare", reason="deadline")
    if isinstance(e, audio.Refused):
        return StreamRefused(f"Tidal's audio was refused: {e}", reason=e.reason)
    if isinstance(e, audio.FetchFailed):
        return TidalError(f"Tidal's CDN failed: {e}", reason=e.reason)
    return TidalError(f"Tidal's song couldn't be prepared: {e}", reason=getattr(e, "reason", "") or "audio")


# ---------- numbers and text (fail closed: no bools, NaN, huge or negative values) ----------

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


def _loads(body):
    def constant(name):
        raise ValueError(name)
    try:
        return json.loads(body, parse_constant=constant)
    except (ValueError, TypeError, RecursionError):  # also an over-long integer literal (int max str digits)
        return None


def is_track_id(value):
    return isinstance(value, str) and bool(TRACK_ID.fullmatch(value))


def _id_of(value):
    """A canonical Tidal track id from an answer's `id` (int or digit string), else None."""
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        value = str(value) if 0 < value < 10 ** 19 else ""
    return value if is_track_id(value) else None


def art_url(cover):
    """imageURL(album.cover, "1280x1280") for a well-formed cover uuid, else ""."""
    if not isinstance(cover, str) or not COVER.fullmatch(cover):
        return ""
    return f"{RESOURCES}/images/{cover.replace('-', '/')}/{ART_SIZE}.jpg"


def ticket_hash(track_id):
    """signedTicket's resource_hash: sha256 of "tid:track:<id lower-cased>" (hex)."""
    return hashlib.sha256(f"{TICKET_PROVIDER}:track:{track_id.lower()}".encode()).hexdigest()


# ---------- metadata (formatTrack) ----------

def _title(track):
    """tidalTrackTitle: the title, plus " (version)" unless the title already carries it."""
    title, version = _text(track.get("title")), _text(track.get("version"), 200)
    if not title or not version:
        return title
    t, v = title.lower(), version.lower()
    if f"({v})" in t or f"[{v}]" in t or f" - {v}" in t or t == v:
        return title
    return f"{title} ({version})"


def _artists(track):
    names = []
    for a in track.get("artists") if isinstance(track.get("artists"), list) else []:
        name = _text(a.get("name"), 200) if isinstance(a, dict) else ""
        if name:
            names.append(name)
    if not names and isinstance(track.get("artist"), dict):
        name = _text(track["artist"].get("name"), 200)
        names = [name] if name else []
    return ", ".join(names[:20])


def _tags(track):
    meta = track.get("mediaMetadata")
    tags = meta.get("tags") if isinstance(meta, dict) else None
    return [t.upper() for t in tags if isinstance(t, str)][:20] if isinstance(tags, list) else []


def quality_label(track):
    """tidalAudioQualityLabel: what Tidal's catalog says the song's best tier is (metadata, not the stream)."""
    tags = _tags(track)
    if "HIRES_LOSSLESS" in tags or "HI_RES_LOSSLESS" in tags:
        return "24bit"
    if "MQA" in tags:
        return "MQA"
    if "LOSSLESS" in tags:
        return "16bit/44.1kHz"
    return {"HI_RES_LOSSLESS": "24bit", "HI_RES": "MQA", "LOSSLESS": "16bit/44.1kHz", "HIGH": "320kbps",
            "LOW": "96kbps"}.get(_text(track.get("audioQuality"), 40).upper(), "")


def parse_track(item):
    """The fields Reef uses from one /v1/tracks or /v1/search/tracks item, or None when it isn't a track."""
    if not isinstance(item, dict):
        return None
    track_id, title = _id_of(item.get("id")), _title(item)
    duration = _num(item.get("duration"), hi=86400)
    if not track_id or not title or not duration:
        return None
    album = item.get("album") if isinstance(item.get("album"), dict) else {}
    isrc = _text(item.get("isrc"), 20).upper()
    return {"id": track_id, "title": title, "artist": _artists(item), "album": _text(album.get("title")),
            "art": art_url(album.get("cover")), "duration": duration, "isrc": isrc if ISRC.fullmatch(isrc) else "",
            "explicit": item.get("explicit") is True, "quality": quality_label(item),
            "audio_quality": _text(item.get("audioQuality"), 40).upper()}


# ---------- the /dl/tid answer and its manifest (fetchAPIDownloadInfo / parseManifestText) ----------

def parse_download(payload, track_id):
    """{kind: direct|dash, ...} from a /dl/tid answer. Raises StreamRefused for previews, protected or malformed
    manifests and anything that isn't a FLAC stream of this track."""
    data = payload.get("data") if isinstance(payload, dict) else None
    if not isinstance(data, dict):
        raise StreamRefused("Tidal's download answer has no data", reason="descriptor")
    if _text(data.get("assetPresentation"), 40).upper() == "PREVIEW":
        raise StreamRefused("Tidal gave only a preview", reason="preview")
    if "trackId" in data and _id_of(data.get("trackId")) != track_id:
        raise StreamRefused("Tidal's download answer is for another track", reason="descriptor")
    manifest = data.get("manifest")
    if not isinstance(manifest, str) or not manifest or len(manifest) > _MANIFEST_B64_MAX:
        raise StreamRefused("Tidal's download answer has no usable manifest", reason="manifest")
    try:
        raw = base64.b64decode(manifest, validate=True)
    except (binascii.Error, ValueError):
        raise StreamRefused("Tidal's manifest isn't base64", reason="manifest") from None
    if not raw or len(raw) > _MANIFEST_MAX:
        raise StreamRefused("Tidal's manifest is empty or too large", reason="manifest")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise StreamRefused("Tidal's manifest isn't UTF-8", reason="manifest") from None
    info = {"audio_quality": _text(data.get("audioQuality"), 40).upper(), "audio_mode": _text(data.get("audioMode"),
            40).upper(), "bit_depth": _int(data.get("bitDepth"), 1, 64), "sample_rate": _int(data.get("sampleRate"),
            1, 1_000_000), "manifest_mime": _text(data.get("manifestMimeType"), 80).lower()}
    if info["audio_mode"] not in ("", "STEREO"):
        raise StreamRefused("Tidal gave a spatial stream Reef doesn't play", reason="unsupported_quality")
    if text.lstrip().startswith("{"):
        info.update(parse_bts(text))
    elif text.lstrip().startswith("<"):
        dash = parse_mpd(text)
        rate = dash.pop("sample_rate")
        if rate and info["sample_rate"] and rate != info["sample_rate"]:
            raise StreamRefused("Tidal's DASH manifest and answer disagree on the sample rate", reason="manifest")
        info["sample_rate"] = info["sample_rate"] or rate
        info.update(dash)
    else:
        raise StreamRefused("Tidal's manifest is neither BTS nor DASH", reason="manifest")
    return info


def parse_bts(text):
    """A BTS JSON manifest: an unencrypted FLAC file at one checked CDN URL."""
    m = _loads(text)
    if not isinstance(m, dict):
        raise StreamRefused("Tidal's BTS manifest isn't JSON", reason="manifest")
    encryption = m.get("encryptionType")
    if encryption not in (None, "NONE") or m.get("keyId"):
        raise StreamRefused("Tidal's stream is encrypted; Reef doesn't decrypt it", reason="encrypted")
    mime = _text(m.get("mimeType"), 80).lower() or "audio/flac"
    codecs = _text(m.get("codecs"), 80).lower()
    if mime != "audio/flac" or codecs not in ("", "flac"):
        raise StreamRefused("Tidal's direct stream isn't a FLAC file", reason="not_flac")
    urls = m.get("urls")
    url = audio.checked_url(urls[0], CDN_HOST) if isinstance(urls, list) and urls else None
    if not url:
        raise StreamRefused("Tidal's direct stream isn't on Tidal's CDN", reason="url")
    return {"kind": "direct", "url": url}


_DASH_NS = "urn:mpeg:dash:schema:mpd:2011"
_MPD_ELEMENTS_MAX = 5000
_MPD_DEPTH_MAX = 12
_ISO_DURATION = re.compile(r"PT(?:([0-9]{1,3})H)?(?:([0-9]{1,4})M)?(?:([0-9]{1,6}(?:\.[0-9]{1,9})?)S)?\Z")
_TEMPLATE_TOKEN = re.compile(r"\$[^$]*\$")


class _Element:
    __slots__ = ("name", "attrs", "children")

    def __init__(self, name, attrs):
        self.name, self.attrs, self.children = name, attrs, []

    def all(self, name):
        return [c for c in self.children if c.name == name]


def _xml(text):
    """The MPD's DASH elements as a small tree. Expat with no DTD, no entities beyond XML's own five, no external
    references and no processing instructions; bounded element count, depth and attribute length."""
    parser = xml.parsers.expat.ParserCreate(namespace_separator="}")
    parser.SetParamEntityParsing(xml.parsers.expat.XML_PARAM_ENTITY_PARSING_NEVER)
    root, stack, count = [], [], [0]

    def refuse(*_):
        raise StreamRefused("Tidal's DASH manifest declares a DTD, entity or instruction", reason="manifest")

    def start(name, attrs):
        count[0] += 1
        if count[0] > _MPD_ELEMENTS_MAX or len(stack) >= _MPD_DEPTH_MAX:
            raise StreamRefused("Tidal's DASH manifest is too large", reason="manifest")
        ns, _, local = name.rpartition("}")
        if any(len(v) > 4096 for v in attrs.values()):
            raise StreamRefused("Tidal's DASH manifest has an over-long attribute", reason="manifest")
        el = _Element(local if ns in ("", _DASH_NS) else None, {k: v for k, v in attrs.items() if "}" not in k})
        (stack[-1].children if stack else root).append(el)
        stack.append(el)

    def end(_name):
        stack.pop()

    parser.StartElementHandler, parser.EndElementHandler = start, end
    for handler in ("StartDoctypeDeclHandler", "EntityDeclHandler", "UnparsedEntityDeclHandler",
                    "NotationDeclHandler", "ExternalEntityRefHandler", "ProcessingInstructionHandler",
                    "SkippedEntityHandler", "ElementDeclHandler", "AttlistDeclHandler"):
        setattr(parser, handler, refuse)
    try:
        parser.Parse(text, True)
    except xml.parsers.expat.ExpatError:
        raise StreamRefused("Tidal's DASH manifest isn't well-formed XML", reason="manifest") from None
    if len(root) != 1 or root[0].name != "MPD":
        raise StreamRefused("Tidal's DASH manifest has no MPD", reason="manifest")
    return root[0]


_REQUIRED = object()


def _digits(value, lo, hi, default=_REQUIRED):
    """A DASH attribute's decimal number in [lo, hi]; an absent one is `default`, or refused when it has none."""
    if value is None and default is not _REQUIRED:
        return default
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{1,12}", value):
        raise StreamRefused("Tidal's DASH manifest has a malformed number", reason="manifest")
    n = int(value)
    if not lo <= n <= hi:
        raise StreamRefused("Tidal's DASH manifest has an out-of-range number", reason="manifest")
    return n


def _iso_seconds(value):
    m = _ISO_DURATION.fullmatch(value or "")
    if not value or not m or not any(m.groups()):
        raise StreamRefused("Tidal's DASH manifest has a malformed duration", reason="manifest")
    h, mi, s = m.groups()
    return int(h or 0) * 3600 + int(mi or 0) * 60 + float(s or 0)


def _contains(el, name):
    return el.name == name or any(_contains(c, name) for c in el.children)


def parse_mpd(text):
    """One static Period with one FLAC audio Representation, a SegmentTemplate whose initialization/media are
    absolute URLs on Tidal's CDN (media with $Number$ as its only identifier), and a SegmentTimeline of S d/r
    entries. Returns {kind: dash, init, media, duration, sample_rate, timescale}. Anything else is refused."""
    mpd = _xml(text)
    if _contains(mpd, "ContentProtection"):
        raise StreamRefused("Tidal's stream is protected; Reef doesn't decrypt it", reason="encrypted")
    if mpd.attrs.get("type", "static") != "static":
        raise StreamRefused("Tidal's DASH manifest isn't a static presentation", reason="manifest")
    if _contains(mpd, "BaseURL") or _contains(mpd, "SegmentList") or _contains(mpd, "SegmentBase"):
        raise StreamRefused("Tidal's DASH manifest addresses segments in an unsupported way", reason="manifest")
    periods = mpd.all("Period")
    if len(periods) != 1:
        raise StreamRefused("Tidal's DASH manifest doesn't have exactly one period", reason="manifest")
    reps = []
    for aset in periods[0].all("AdaptationSet"):
        for rep in aset.all("Representation"):
            mime = (rep.attrs.get("mimeType") or aset.attrs.get("mimeType") or "").lower()
            ctype = (rep.attrs.get("contentType") or aset.attrs.get("contentType") or "audio").lower()
            if mime.startswith("audio/") or ctype == "audio":
                reps.append((aset, rep, mime))
    if len(reps) != 1:
        raise StreamRefused("Tidal's DASH manifest doesn't have exactly one audio stream", reason="manifest")
    aset, rep, mime = reps[0]
    codecs = (rep.attrs.get("codecs") or aset.attrs.get("codecs") or "").lower()
    if mime != "audio/mp4" or codecs != "flac":
        raise StreamRefused("Tidal's DASH stream isn't FLAC in MP4", reason="not_flac")
    templates = rep.all("SegmentTemplate") or aset.all("SegmentTemplate")
    if len(templates) != 1:
        raise StreamRefused("Tidal's DASH manifest has no single segment template", reason="manifest")
    tpl = templates[0]
    timescale = _digits(tpl.attrs.get("timescale"), 1, 10_000_000, default=1)
    start = _digits(tpl.attrs.get("startNumber"), 0, 1_000_000, default=1)
    if _digits(tpl.attrs.get("presentationTimeOffset"), 0, 10 ** 12, default=0):
        raise StreamRefused("Tidal's DASH manifest has a time offset Reef doesn't apply", reason="manifest")
    init, media = tpl.attrs.get("initialization") or "", tpl.attrs.get("media") or ""
    if _TEMPLATE_TOKEN.search(init) or [t for t in _TEMPLATE_TOKEN.findall(media) if t != "$Number$"] \
            or "$Number$" not in media or media.replace("$Number$", "").count("$"):
        raise StreamRefused("Tidal's DASH segment template uses identifiers Reef doesn't fill", reason="manifest")
    timelines = tpl.all("SegmentTimeline")
    if len(timelines) != 1:
        raise StreamRefused("Tidal's DASH manifest has no segment timeline", reason="manifest")
    count, ticks = 0, 0
    for s in timelines[0].children:
        if s.name != "S":
            raise StreamRefused("Tidal's DASH timeline has an unknown entry", reason="manifest")
        d = _digits(s.attrs.get("d"), 1, 10 ** 10)
        r = _digits(s.attrs.get("r"), 0, 100_000, default=0)  # r="-1" (repeat to the end) is refused here
        _digits(s.attrs.get("t"), 0, 10 ** 13, default=0)
        count += r + 1
        ticks += d * (r + 1)
        if count > audio.Limits.max_segments:
            raise StreamRefused("Tidal's DASH manifest lists too many segments", reason="segments")
    if not count:
        raise StreamRefused("Tidal's DASH manifest lists no segments", reason="segments")
    duration = ticks / timescale
    if duration > _MAX_SONG_S:
        raise StreamRefused("Tidal's DASH stream is longer than Reef materializes", reason="duration")
    declared = mpd.attrs.get("mediaPresentationDuration")
    if declared is not None and abs(_iso_seconds(declared) - duration) > _TIMELINE_SLACK_S:
        raise StreamRefused("Tidal's DASH timeline doesn't add up to its duration", reason="manifest")
    init_url = audio.checked_url(init, CDN_HOST)
    urls = [audio.checked_url(media.replace("$Number$", str(n)), CDN_HOST) for n in range(start, start + count)]
    if not init_url or not all(urls):
        raise StreamRefused("Tidal's DASH segments aren't on Tidal's CDN", reason="url")
    rate = _digits(rep.attrs.get("audioSamplingRate"), 1, 1_000_000, default=None)
    return {"kind": "dash", "init": init_url, "media": urls, "duration": duration, "sample_rate": rate,
            "timescale": timescale}


def satisfies(info, quality):
    """satisfiesQuality on the gateway's own claims (isHiResInfo / isCDLosslessInfo). The file's probed depth and
    rate decide afterwards (media_matches); a claim alone never makes a stream play."""
    bits, rate, tier = info.get("bit_depth"), info.get("sample_rate"), info.get("audio_quality")
    hi_res = bits > 16 if bits else (tier in ("HI_RES", "HI_RES_LOSSLESS") or bool(rate and rate > 44100))
    if quality == "HI_RES_LOSSLESS":
        return hi_res
    if quality == "LOSSLESS":
        if hi_res or (bits and bits > 16) or (rate and rate > 48000):
            return False
        return tier == "LOSSLESS" or bool(bits and bits <= 16)
    return False


def media_matches(quality, bits, rate):
    """The actual file's depth/rate against the tier: what's probed, not what was claimed, decides."""
    if not bits or not rate:
        return False
    if quality == "HI_RES_LOSSLESS":
        return bits > 16
    return bits <= 16 and rate <= 48000


def full_length(actual, expected):
    """validateDownloadedDuration: within _SLACK_S of the song's length; a ~30 s file of a longer song is a preview."""
    if not actual or not expected:
        return False, "duration"
    if abs(actual - expected) <= _SLACK_S:
        return True, ""
    return False, "preview" if actual <= 35 and expected > 45 else "duration"


# ---------- the source ----------

class _Op:
    """One call's cancel event and deadline, shared by its gateway requests and waits."""

    def __init__(self, cancel=None, deadline_s=GATEWAY_DEADLINE, monotonic=time.monotonic):
        self.cancel = cancel
        self._monotonic = monotonic
        self.deadline = monotonic() + deadline_s

    def remaining(self):
        return self.deadline - self._monotonic()


class Tidal(Source):
    key = "td"
    name = "Tidal"
    can_keep = False       # keeping a gateway stream is not proven until integration
    codec_label = "FLAC"

    def __init__(self, host=None, store=None, session=None, cdn=None, quality=DEFAULT_QUALITY, tools=None,
                 limits=None):
        self._host = host      # the signed-session host; signed_session.default_host() on first use
        self._store = store or audio.Store()
        self._session = session
        self._cdn = cdn
        self._quality = quality
        self._tools = tools    # {"ffmpeg": path, "ffprobe": path} for tests; found on first use otherwise
        self._limits = limits or audio.Limits()
        self._lock = threading.Lock()
        self._epoch = 0        # bumped by clear(): nothing asked for before one is kept or returned
        self._seq = 0          # counts forget() calls
        self._gens = {}        # native id -> the _seq of its latest forget(id)
        self._meta = {}        # native id -> (meta, monotonic time)
        self._searches = {}    # (query, limit) -> ([meta], monotonic time)
        self._abort = threading.Event()  # set by clear(): in-flight work stops at its next check
        self._auth = {}        # native id -> (materialization id, auth_generation) of its direct TIDAL file

    # ---------- state ----------

    def enabled(self):
        return FLAG in settings.SCHEMA and bool(settings.get(FLAG))

    def describe(self):
        return {**super().describe(), "catalog_only": False, "playback": "direct", "requires_connection": True}

    def _require_enabled(self):
        if not self.enabled():
            raise TidalError("Tidal is off", reason="off")

    def _snapshot(self):
        """(epoch, forget count, abort event) now: work started here is stale once clear() runs or once any id it
        touches is forgotten afterwards (that id's generation passes the count), whichever id that turns out to be."""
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
            raise TidalError("Tidal's song was dropped while it was being prepared", reason="superseded")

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
        """The parsed answer of one public GET https://tidal.com/v1/<path>. Redirects are refused unless they stay on
        tidal.com; bodies are bounded; one retry for a dropped connection or a 5xx."""
        query = "&".join(f"{k}={quote(str(v), safe='')}" for k, v in
                         [("countryCode", COUNTRY), ("locale", LOCALE), ("deviceType", DEVICE), *params])
        url = f"{API}/{path}?{query}"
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
            raise TidalError(f"Tidal's catalog failed: {e}", reason=e.reason) from None
        if status == 404:
            raise TidalError("Tidal has no such track", reason="not_found")
        if status == 429:
            raise TidalError("Tidal's catalog is rate limiting", reason="rate_limited", status=429)
        if status != 200:
            raise TidalError(f"Tidal's catalog answered {status}", reason=f"http_{status}", status=status)
        data = _loads(body)
        if not isinstance(data, dict):
            raise TidalError("Tidal's catalog answer isn't JSON", reason="malformed")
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
                            raise audio.Refused("Tidal redirected off tidal.com", "redirect")
                        continue
                    if r.status_code != 200:
                        return r.status_code, b""
                    length = audio.content_length(r.headers)
                    if length is not None and length > _API_MAX:
                        raise audio.Refused("Tidal's answer is too large", "size")
                    body = bytearray()
                    started = time.monotonic()
                    for chunk in r.iter_content(64 * 1024):
                        body += chunk
                        if len(body) > _API_MAX:
                            raise audio.Refused("Tidal's answer is too large", "size")
                        if time.monotonic() - started > _DEADLINE_S:
                            raise audio.DeadlineExceeded("Tidal's answer is too slow")
                        budget.check()
                    return 200, bytes(body)
            raise audio.Refused("Tidal redirected too many times", "redirect")
        except (requests.ConnectionError, requests.Timeout, requests.exceptions.ChunkedEncodingError) as e:
            raise audio.FetchFailed(f"Tidal's catalog is unreachable ({type(e).__name__})", "network") from None
        except requests.RequestException as e:
            raise audio.FetchFailed(f"Tidal's catalog request failed ({type(e).__name__})", "network") from None

    @staticmethod
    def _put(table, key, value):
        if len(table) >= META_MAX:
            table.pop(next(iter(table)))
        table[key] = (value, time.monotonic())

    def _remember(self, native_id, meta, snap):
        """Keep one song's metadata unless clear() or forget(native_id) ran since `snap` (checked under the same lock
        as the write, so neither can land in between). False when it wasn't kept."""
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
            body = self._api("search/tracks", [("query", q), ("limit", limit), ("offset", 0)])
            items = body.get("items")
            if not isinstance(items, list):
                raise TidalError("Tidal's search answer has no items", reason="malformed")
            metas = [m for m in (parse_track(i) for i in items[:SEARCH_MAX]) if m][:limit]
            self._fence(snap)
            self._remember_search((q.lower(), limit), metas, snap)
        return [self._track(m) for m in metas]

    def _track(self, meta):
        t = {"id": self.track_id(meta["id"]), "title": meta["title"], "channel": meta["artist"],
             "duration": round(meta["duration"]), "source": self.key}
        if meta["art"]:
            t["thumb"] = t["art"] = meta["art"]
        for k in ("album", "isrc", "quality"):
            if meta[k]:
                t[k] = meta[k]
        if meta["explicit"]:
            t["explicit"] = True
        return t

    def track(self, native_id, fresh=False):
        """The song's metadata: remembered (META_TTL) or GET /v1/tracks/<id>. Raises TidalError (off, bad id too)."""
        self._require_enabled()
        if not is_track_id(native_id):
            raise TidalError("Not a Tidal track id", reason="bad_id")
        snap = self._snapshot()
        with self._lock:
            hit = self._meta.get(native_id)
        if hit and not fresh and time.monotonic() - hit[1] < META_TTL:
            return hit[0]
        meta = parse_track(self._api(f"tracks/{native_id}", []))
        if not meta or meta["id"] != native_id:
            raise TidalError("Tidal answered with another track", reason="malformed")
        self._fence(snap, native_id)
        if not self._remember(native_id, meta, snap):
            raise TidalError("Tidal's song was dropped while it was being prepared", reason="superseded")
        return meta

    def info(self, native_id, hint=None):
        try:
            meta = self.track(native_id)
        except (TidalError, requests.RequestException):
            return {}
        return {"title": meta["title"], "artist": meta["artist"], "album": meta["album"], "art": meta["art"],
                "duration": round(meta["duration"]), "isrc": meta["isrc"]}

    def art(self, native_id, size):
        try:
            url = self.track(native_id)["art"]
        except (TidalError, requests.RequestException):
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
                        raise ConnectionNeeded("Tidal's signed-session helper isn't installed",
                                               reason="helper_missing") from None
                    self._host = signed_session.default_host()
        return self._host

    def _signed(self, op, snap, native_id, path, body, headers=None):
        """The decoded JSON of one signed POST; host errors become TidalErrors. The fence is checked after the
        answer, so one that lands after clear()/forget() is never used."""
        self._fence(snap, native_id)
        left = op.remaining()
        if left <= 0:
            raise TidalError("Tidal didn't answer in time", reason="deadline")
        try:
            data = self._signed_host().signed_json(PROVIDER, "POST", path, body=body, headers=headers,
                                                   cancel=op.cancel, deadline_s=min(left, 300))
        except TidalError:
            raise
        except Exception as e:
            mapped = _from_host(e)
            if mapped is None:
                raise
            raise mapped from None
        self._fence(snap, native_id)
        if not isinstance(data, dict):
            raise StreamRefused("Tidal's gateway answer isn't an object", reason="descriptor")
        return data

    def _ticket(self, op, snap, native_id):
        data = self._signed(op, snap, native_id, "/tickets", {"capability": "download_ticket",
                                                              "provider": TICKET_PROVIDER,
                                                              "resource_hash": ticket_hash(native_id)})
        ticket = data.get("ticket_id") or data.get("ticket")
        if not isinstance(ticket, str) or not re.fullmatch(r"[A-Za-z0-9._~:+/=-]{1,512}", ticket.strip()):
            raise TidalError("Tidal's gateway gave no download ticket", reason="ticket")
        return ticket.strip()

    def _download_info(self, op, snap, native_id, quality):
        """buildFallbackQualities + fetchDownloadInfo for the API only: a fresh ticket per attempt (kept for
        poll_existing), a lower tier than asked moves on only when the gateway confirms it, never silently."""
        chain = FALLBACKS[quality]
        for i, candidate in enumerate(chain):
            confirmed = False
            ticket = None
            last = None
            for attempt in range(_ATTEMPTS):
                try:
                    if not ticket:
                        ticket = self._ticket(op, snap, native_id)
                    payload = self._signed(op, snap, native_id, DL_PATH, {"id": native_id, "quality": candidate},
                                           headers={"X-Zarz-Ticket": ticket})
                    ticket = None
                    info = parse_download(payload, native_id)
                    if satisfies(info, candidate):
                        info["quality"] = candidate
                        return info
                    last = StreamRefused(f"Tidal gave another tier than {candidate}", reason="quality")
                    confirmed = True
                    break
                except StreamRefused as e:
                    if e.reason != "preview" or candidate == chain[-1]:
                        raise
                    last, confirmed = e, True  # isDeterministicDownloadError: a preview is a confirmed absence
                    break
                except TidalError as e:
                    if isinstance(e, ConnectionNeeded) or e.reason in ("cancelled", "deadline", "superseded", "off"):
                        raise
                    code = getattr(e, "gateway_code", "") or ""
                    if _DETERMINISTIC.fullmatch(code.upper()):
                        last, confirmed = e, True
                        break
                    if e.retry_mode not in ("new_ticket", "poll_existing") or not getattr(e, "retryable", False) \
                            or attempt + 1 >= _ATTEMPTS:
                        raise
                    if e.retry_mode != "poll_existing":
                        ticket = None
                    self._wait(op, e.retry_after)
                    last = e
            if i + 1 < len(chain) and confirmed:
                logger.info(f"tidal id={native_id} quality={candidate} unavailable: {chain[i + 1]}")
                continue
            raise last or TidalError("Tidal gave no usable answer", reason="descriptor")
        raise TidalError("Tidal gave no usable answer", reason="descriptor")  # pragma: no cover

    def _wait(self, op, seconds):
        delay = min(max(float(seconds or 0), 0.5), _RETRY_SLEEP_MAX)
        if delay >= op.remaining():
            raise TidalError("Tidal asked to wait longer than this request may", reason="rate_limited",
                             retry_after=seconds)
        if op.cancel is not None and op.cancel.wait(delay):
            raise TidalError("Tidal request cancelled", reason="cancelled")
        if op.cancel is None:
            time.sleep(delay)

    # ---------- streams ----------

    def resolve(self, native_id, turn=None, cancel=None):
        """A direct, probed FLAC URL or a materialized FLAC file for the song at the configured quality (LOSSLESS by
        default). Raises TidalError subclasses; never returns an empty or partial answer."""
        self._require_enabled()
        if self._quality not in QUALITIES:
            raise StreamRefused(f"Reef plays Tidal only as FLAC ({', '.join(QUALITIES)}), not {self._quality}",
                                reason="unsupported_quality")
        snap = self._snapshot()  # before the metadata, so a forget(id) during that lookup fences this resolve too
        meta = self.track(native_id)
        abort = snap[2]
        cancel = _Either(cancel, abort)
        host = self._signed_host()
        if _direct_host(host):
            entry = self._resolve_direct(host, native_id, meta, snap, cancel)
            logger.info(f"tidal id={native_id} resolve=direct quality={entry['quality']} "
                        f"bits={entry['bit_depth']} rate={entry['sample_rate']}")
            return entry
        op = _Op(cancel)
        info = self._download_info(op, snap, native_id, self._quality)
        if info["kind"] == "direct":
            entry = self._direct(native_id, meta, info, snap, cancel)
        else:
            entry = self._materialize(native_id, meta, info, snap, cancel)
        logger.info(f"tidal id={native_id} resolve={info['kind']} quality={info['quality']} "
                    f"bits={entry['bit_depth']} rate={entry['sample_rate']}")
        return entry

    def _resolve_direct(self, host, native_id, meta, snap, cancel):
        """The official manifest first (the song's real catalog length as expected_s, the configured quality, no
        fallback), then the accepted materializer. Every fence, the budget and the publish also require the manifest's
        auth_generation to still be the live linked session's; the published file is bound to it for usable()."""
        self._fence(snap, native_id)
        try:
            info = host.tidal_manifest(native_id, self._quality, expected_s=meta["duration"], cancel=cancel,
                                       deadline_s=GATEWAY_DEADLINE)
        except TidalError:
            raise
        except Exception as e:
            mapped = _from_direct(e)
            if mapped is None:
                raise
            raise mapped from None
        generation = info.get("auth_generation") if isinstance(info, dict) else None
        if type(generation) is not int or info.get("kind") != "dash" or info.get("presentation") != "FULL" \
                or info.get("drm") is not False or info.get("quality") != self._quality:
            raise StreamRefused("TIDAL's manifest isn't the song's full, unprotected audio", reason="manifest")

        def live():
            return self._current(snap, native_id) and host.tidal_is_current(generation) is True

        if not live():
            raise TidalError("Tidal's song was dropped while it was being prepared", reason="superseded")
        entry = self._materialize(native_id, meta, info, snap, cancel, live=live)
        with self._lock:
            self._auth[native_id] = (entry["materialized"]["id"], generation)
            if len(self._auth) > META_MAX * 4:
                held = set(self._store.keys())
                self._auth = {k: v for k, v in self._auth.items() if k in held}
        return {**entry, "auth_generation": generation}

    def _direct(self, native_id, meta, info, snap, cancel):
        budget = audio.Budget(30, cancel=cancel, fence=lambda: self._current(snap, native_id))
        try:
            status, headers, head = audio.fetch(self._cdn_session(), info["url"], CDN_HOST, budget=budget,
                                                max_bytes=_PROBE_BYTES, headers=_CDN_HEADERS,
                                                rng=f"bytes=0-{_PROBE_BYTES - 1}", head=True)
        except audio.AudioError as e:
            raise _from_audio(e) from None
        si = audio.flac_streaminfo(head)
        if not si:
            raise StreamRefused("Tidal's direct file isn't FLAC", reason="not_flac")
        ok, why = full_length(si["duration"], meta["duration"])
        if not ok:
            raise StreamRefused("Tidal's direct file isn't the whole song", reason=why)
        self._check_quality(info, si["bits"], si["sample_rate"])
        self._fence(snap, native_id)
        return {"url": info["url"], "headers": dict(_CDN_HEADERS), "mime": "audio/flac", "ext": "flac",
                "duration": si["duration"], "codec": "flac", "bit_depth": si["bits"],
                "sample_rate": si["sample_rate"], "protocol": "progressive", "quality": info["quality"]}

    def _check_quality(self, info, bits, rate):
        if not media_matches(info["quality"], bits, rate):
            raise StreamRefused(f"Tidal's audio isn't {info['quality']} ({bits} bit / {rate} Hz)", reason="quality")
        if (info.get("bit_depth") and info["bit_depth"] != bits) or (info.get("sample_rate")
                                                                      and info["sample_rate"] != rate):
            raise StreamRefused("Tidal's audio isn't what its gateway said it is", reason="quality")

    def _materialize(self, native_id, meta, info, snap, cancel, live=None):
        live = live or (lambda: self._current(snap, native_id))
        ok, why = full_length(info["duration"], meta["duration"])
        if not ok:
            raise StreamRefused("Tidal's DASH stream isn't the whole song", reason=why)
        ffmpeg, ffprobe = self._tool("ffmpeg"), self._tool("ffprobe")
        limits = self._limits
        budget = audio.Budget(MATERIALIZE_DEADLINE, cancel=cancel, fence=live)
        joined = out = None
        try:
            with audio.slot(budget):
                joined = audio.download_segments(self._cdn_session(), info["init"], info["media"], CDN_HOST,
                                                 store=self._store, budget=budget, limits=limits,
                                                 headers=_CDN_HEADERS)
                out, fd = self._store.new_file(".flac")
                os.close(fd)
                audio.to_flac(joined, out, budget=budget, limits=limits, ffmpeg=ffmpeg)
                self._store.discard(joined)
                joined = None
                probed = audio.probe(out, budget=budget, limits=limits, ffprobe=ffprobe)
            with open(out, "rb") as f:
                si = audio.flac_streaminfo(f.read(64))
            if probed["codec"] != "flac" or probed["format"] != "flac" or not si or not si["duration"]:
                raise StreamRefused("Tidal's converted audio isn't FLAC", reason="not_flac")
            if abs(si["duration"] - probed["duration"]) > 0.5 or si["sample_rate"] != probed["sample_rate"] \
                    or (probed["bits"] and si["bits"] != probed["bits"]):
                raise StreamRefused("Tidal's converted audio disagrees with itself", reason="not_flac")
            if abs(si["duration"] - info["duration"]) > _TIMELINE_SLACK_S:
                raise StreamRefused("Tidal's converted audio is shorter than its manifest", reason="duration")
            ok, why = full_length(si["duration"], meta["duration"])
            if not ok:
                raise StreamRefused("Tidal's converted audio isn't the whole song", reason=why)
            self._check_quality(info, si["bits"], si["sample_rate"])
            size = os.stat(out).st_size
            digest = audio.sha256_file(out, budget)
            budget.check()
            tag = self._store.publish(native_id, out, live)
            published, out = out, None
        except audio.AudioError as e:
            raise _from_audio(e) from None
        finally:
            if joined:
                self._store.discard(joined)
            if out:
                self._store.discard(out)
        return {"file": published, "mime": "audio/flac", "ext": "flac", "duration": si["duration"],
                "codec": "flac", "bit_depth": si["bits"], "sample_rate": si["sample_rate"], "bytes": size,
                "sha256": digest, "protocol": "file", "quality": info["quality"],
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
            self._auth.pop(native_id, None)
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
            self._auth.clear()
            self._abort.set()
            self._abort = threading.Event()
        self._store.clear()

    def usable(self, native_id, entry):
        # Fails closed: reused only while on, for a canonical id, and (a file) while it's still the live one.
        if not self.enabled() or not is_track_id(native_id) or not isinstance(entry, dict):
            return False
        host = self._signed_host()
        if _direct_host(host):
            # Direct TIDAL: only this song's file made under the still-live linked session (no Disconnect, newer
            # session or terminal refusal by TIDAL since, whether or not a route ran).
            with self._lock:
                bound = self._auth.get(native_id)
            mat = entry.get("materialized")
            if bound is None or entry.get("protocol") != "file" or not isinstance(mat, dict) \
                    or mat.get("id") != bound[0] or host.tidal_is_current(bound[1]) is not True:
                return False
            return audio.file_entry_ok(self._store, native_id, entry)
        if entry.get("protocol") == "file":
            return audio.file_entry_ok(self._store, native_id, entry)
        return entry.get("protocol") == "progressive" and isinstance(entry.get("url"), str) \
            and bool(audio.checked_url(entry["url"], CDN_HOST))

    def media_url(self, url, base=None, playlist=False):
        """The stream proxy's check (Source.media_url): `url` (resolved against `base`, for a redirect) on Tidal's
        audio CDN (CDN_HOST); None for anything else, for a playlist and while off."""
        if playlist or not self.enabled():
            return None
        return audio.checked_url(url, CDN_HOST, base=base)


def _direct_host(host):
    """Whether `host` is Reef's direct connection service (the default one is): it hands out TIDAL's official
    manifests and says whether their session is still live."""
    return callable(getattr(host, "tidal_manifest", None)) and callable(getattr(host, "tidal_is_current", None))


_DIRECT_MESSAGES = {"superseded": "Tidal's connection changed while the song was being prepared",
                    "cancelled": "Tidal request cancelled", "deadline_exceeded": "Tidal didn't answer in time",
                    "protocol_error": "Tidal's answer couldn't be read",
                    "request_refused": "Reef refused the Tidal request",
                    "store_error": "Reef's private Tidal files are unavailable",
                    "auth_refused": "Tidal refused the linked account", "pending_state": "Tidal isn't linked"}


def _from_direct(e):
    """The TidalError for a direct client's error (tidal_direct.TidalDirectError, matched by its typed code), or
    None for anything else. Fixed text only: never the exception's own text."""
    from sources import tidal_direct
    if not isinstance(e, tidal_direct.TidalDirectError):
        return None
    reason = e.reason if isinstance(e.reason, str) and re.fullmatch(r"[a-z0-9_]{1,64}", e.reason) else ""
    if e.code == "setup_required":
        return ConnectionNeeded("Tidal isn't set up on this Reef server",
                                reason=reason if reason in ("setup_required", "config_invalid") else "setup_required")
    if e.code == "connection_required":
        return ConnectionNeeded("Tidal isn't linked: link it in the iPhone app",
                                reason=reason if reason in ("not_connected", "expired") else "not_connected")
    if e.code == "stream_refused":
        return StreamRefused("Tidal can't play this song in full", reason=reason or "stream_refused")
    if e.code == "provider_unavailable":
        status = e.status if type(e.status) is int else 0
        err = TidalError("Tidal is unavailable right now", reason=reason or "provider_unavailable", status=status,
                         retry_after=_seconds(e.retry_after))
        err.retryable = True
        return err
    word = {"deadline_exceeded": "deadline"}.get(e.code, e.code)
    return TidalError(_DIRECT_MESSAGES.get(e.code, "Tidal's request failed"),
                      reason=word if re.fullmatch(r"[a-z0-9_]{1,64}", str(word)) else "direct")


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


SOURCE = Tidal()
