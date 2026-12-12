"""SoundCloud (soundcloud.com): search and full-length streams from SoundCloud's own CDN. Off unless the `soundcloud`
setting (REEF_SOUNDCLOUD) is on.

The contract is the public api-v2 the soundcloud.com site calls, as the Mornye/SpotiFLAC SoundCloud extension 1.0.11
uses it (`sources/provenance/README.md`, `docs/sources/soundcloud.md`). No account or cookies: a public `client_id` is
read from the soundcloud.com page or one of its a-v2.sndcdn.com script bundles (bounded, refreshed once when the API
answers 401/403). `search/tracks` and `tracks/<id>` give a track's `media.transcodings`; each transcoding's URL, asked
with the client_id and the track's `track_authorization`, answers {"url": <signed CDN URL>}.

What plays (checked 2026-10-22, docs/sources/soundcloud.md):
  aac_160k / aac_96k  HLS, fMP4 AAC-LC (init.mp4 + dataNNN.m4s, absolute signed URLs on
                      playback.media-streaming.soundcloud.cloud, EXT-X-ENDLIST, durations sum to the full track)
  mp3_*               progressive, one whole MP3 file on cf-media.sndcdn.com (older uploads)
Never used: snipped / preview transcodings and SNIP/BLOCK tracks (30 s previews), the cbc/ctr-encrypted-hls DRM
protocols, Opus, and anything whose length isn't the track's. An HLS stream is handed on as its media playlist,
validated and rewritten here (absolute https URIs on SoundCloud's CDN only, bounded size/segments/nesting, no
encryption but plain AES-128 from the same CDN): the entry carries the playlist bytes in `hls_manifest` with mime
application/vnd.apple.mpegurl, never as an audio file; the streamer answers /api/stream with it as is. The player
fetches the segments itself and Reef can't re-sign them midway, so a playlist whose signatures (~2 h) end before the
track does, or whose expiry isn't known, isn't handed on at all (`lasts`).

Native ids are SoundCloud's numeric track ids; tracks are "sc:<id>". Track details are remembered briefly (their
`track_authorization` is short-lived) and looked up again by id, so info/art work cold. Every URL taken from a
response is checked against the hosts it must be on before Reef fetches it, and again at every redirect.
"""
import base64
import json
import logging
import math
import re
import threading
import time
from http.cookiejar import DefaultCookiePolicy
from urllib.parse import parse_qsl, urlencode, urljoin, urlsplit

import requests

import config
import settings

from .base import BROWSER_UA, Source

logger = logging.getLogger(__name__)

API = "https://api-v2.soundcloud.com"
HOME = "https://soundcloud.com/"
HLS_MIME = "application/vnd.apple.mpegurl"
_TIMEOUT = (4, 10)
_PROBE_TIMEOUT = (4, 8)
_DEADLINE_S = 20  # longest one body may take to arrive, whatever the per-read timeout
_ATTEMPTS = 2  # one retry for a dropped connection, a timeout or a 5xx; never for a 4xx
_MAX_REDIRECTS = 3
_API_MAX = 2 * 1024 * 1024  # a 50-track search answer is ~400 KB
_HOME_MAX = 2 * 1024 * 1024  # the page is ~75 KB
_BUNDLE_MAX = 8 * 1024 * 1024  # the bundle holding client_id is ~1-3 MB
_BUNDLES_TRIED = 8  # the last ones on the page, newest first (where client_id lives)
_MANIFEST_MAX = 2 * 1024 * 1024  # a 2 h track's playlist is ~180 KB
_MAX_SEGMENTS = 8000
_MAX_DEPTH = 3  # master -> (audio rendition | variant) -> media playlist
_MAX_HLS_DURATION = 12 * 3600
_MAX_CANDIDATES = 4
_CLIENT_TTL = 6 * 3600
_CLIENT_RETRY_S = 60  # after a failed client_id discovery, don't scrape the site again for this long
_TRACK_TTL = 300  # a track's track_authorization doesn't live long
_MAX_REMEMBERED = 500
_MIN_BYTES_PER_S = 8000  # a whole progressive file is at least 64 kbps
# A stream is the full track when its length is within this of the track's own (`full_duration`).
_SLACK_S = 3.0
_SLACK_RATIO = 0.02
_HLS_MARGIN_S = 60  # an HLS stream's signatures must outlive the whole track by this much
_FILE_MARGIN_S = 30  # a progressive file's only until the proxy opens it (a later 403 re-resolves)

_TRACK_ID = re.compile(r"[1-9][0-9]{0,19}")  # ASCII only, always fullmatch()ed (see _is_track_id)
_CLIENT_ID = re.compile(rb"""client_id["']?\s*[:=]\s*["']?([A-Za-z0-9]{32})(?![A-Za-z0-9])""")
_BUNDLE = re.compile(rb'<script[^>]*\ssrc="(https://a-v2\.sndcdn\.com/assets/[A-Za-z0-9._/-]{1,200}\.js)"')
_STREAM_PATH = re.compile(r"/media/soundcloud:tracks:([1-9][0-9]{0,19})/[A-Za-z0-9-]{1,64}/stream/(hls|progressive)")
_ART_PATH = re.compile(r"^(/[A-Za-z0-9_-]{1,200})-(?:large|original|crop|t\d{2,4}x\d{2,4})\.(jpg|jpeg|png)$", re.I)
_ART_HOST = re.compile(r"^i[0-9]\.sndcdn\.com$")
_ACCEPTED_POLICIES = (None, "ALLOW", "MONETIZE")  # SNIP = a 30 s preview, BLOCK = not playable here

_HEADERS = {"User-Agent": BROWSER_UA}
_API_HEADERS = {"User-Agent": BROWSER_UA, "Accept": "application/json, text/plain, */*",
                "Origin": "https://soundcloud.com", "Referer": "https://soundcloud.com/"}


def _host_is(*exact, suffix=None):
    """A host check: one of `exact`, or a proper subdomain of `suffix` (DNS labels only)."""
    pattern = re.compile(r"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+" + re.escape(suffix) + "$") if suffix else None
    return lambda host: host in exact or bool(pattern and pattern.match(host))


_API_HOST = _host_is("api-v2.soundcloud.com")
_HOME_HOST = _host_is("soundcloud.com")
_BUNDLE_HOST = _host_is("a-v2.sndcdn.com")
_FILE_HOST = _host_is("cf-media.sndcdn.com")  # progressive files
_HLS_HOST = _host_is("cf-hls-media.sndcdn.com", suffix="media-streaming.soundcloud.cloud")  # playlists, segments, keys


def _is_track_id(value):
    """True for a canonical SoundCloud track id: a str of 1-20 ASCII digits, no leading zero, nothing around it."""
    return isinstance(value, str) and bool(_TRACK_ID.fullmatch(value))


def _number(value):
    """`value` as a finite positive int/float, else None (bools, strings and NaN aren't numbers here)."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value <= 0:
        return None
    return value


def lasts(protocol, expire, duration, now):
    """Whether a stream signed until `expire` (epoch s) is still worth handing out at `now`. A player fetches an HLS
    playlist's segments itself and Reef can't re-sign them midway, so they must outlive the whole track
    (+_HLS_MARGIN_S) and an HLS stream whose expiry isn't known never lasts. A progressive file's signature only
    has to last until the proxy opens it (a later Range request that gets 403 re-resolves); without one it lasts
    as long as the streamer keeps any entry."""
    if protocol == "hls":
        return bool(_number(expire) and _number(duration)) and expire - now > duration + _HLS_MARGIN_S
    if protocol == "progressive":
        return expire is None or bool(_number(expire)) and expire - now > _FILE_MARGIN_S
    return False


class Unavailable(RuntimeError):
    """SoundCloud didn't answer usefully (network, HTTP status, not JSON) or has no full stream for a track."""


class UnsupportedStream(Unavailable):
    """A stream SoundCloud offered that Reef won't hand on: malformed, partial, DRM or off SoundCloud's CDN."""


class _Refused(Exception):
    """api-v2 answered 401/403 for a stream: the client_id or the track_authorization went stale."""


_session = requests.Session()
_session.cookies.set_policy(DefaultCookiePolicy(allowed_domains=[]))  # never keep a cookie SoundCloud sets


def checked_url(url, host_ok, base=None):
    """`url` (resolved against `base`) as https on a host `host_ok` accepts, with no port, userinfo, fragment or
    characters that could break out of a playlist line or a quoted attribute; else None. The query is kept as is
    (CDN signatures cover it)."""
    if not isinstance(url, str) or not url or len(url) > 4096 or re.search(r'[\x00-\x20"\x7f<>\\]', url):
        return None
    try:
        if base is not None:
            url = urljoin(base, url)
        u = urlsplit(url)
        port = u.port
    except ValueError:
        return None
    host = (u.hostname or "").lower()
    if (u.scheme != "https" or not host or not host_ok(host) or port not in (None, 443) or u.username is not None
            or u.password is not None or u.fragment or not u.path.startswith("/")):
        return None
    return f"https://{host}{u.path}" + (f"?{u.query}" if u.query else "")


def _fetch(url, host_ok, max_bytes, headers=None, timeout=_TIMEOUT, attempts=_ATTEMPTS):
    """(status, headers, body, final url) of one GET. Redirects are followed by hand, each Location checked against
    `host_ok` first; a body is read only for a 2xx and only up to `max_bytes` (more raises). Retried once on a
    dropped connection / timeout / 5xx."""
    first = checked_url(url, host_ok)
    if not first:
        raise UnsupportedStream("Refused a URL off SoundCloud's hosts")
    err = None
    for _ in range(attempts):
        target = first
        try:
            for _hop in range(_MAX_REDIRECTS + 1):
                with _session.get(target, headers={**_HEADERS, **(headers or {})}, timeout=timeout, stream=True,
                                  allow_redirects=False) as r:
                    if r.status_code in (301, 302, 303, 307, 308):
                        target = checked_url(r.headers.get("Location"), host_ok, base=target)
                        if not target:
                            raise UnsupportedStream("SoundCloud redirected off its own hosts")
                        continue
                    if r.status_code >= 500:
                        err = Unavailable(f"SoundCloud answered {r.status_code}")
                        break
                    if not 200 <= r.status_code < 300:
                        return r.status_code, r.headers, b"", target
                    body = bytearray()
                    deadline = time.monotonic() + _DEADLINE_S
                    for chunk in r.iter_content(64 * 1024):
                        body += chunk
                        if len(body) > max_bytes:
                            raise Unavailable("SoundCloud's answer is too large")
                        if time.monotonic() > deadline:
                            raise Unavailable("SoundCloud's answer is too slow")
                    return r.status_code, r.headers, bytes(body), target
            else:
                raise Unavailable("SoundCloud redirected too many times")
        except (requests.ConnectionError, requests.Timeout, requests.exceptions.ChunkedEncodingError) as e:
            err = e
        except requests.RequestException as e:
            # Only the type: a requests error's text carries the URL, i.e. the client_id, track_authorization and
            # CDN signature.
            raise Unavailable(f"SoundCloud's answer failed ({type(e).__name__})") from None
    reason = str(err) if isinstance(err, Unavailable) else type(err).__name__
    raise Unavailable(f"SoundCloud didn't answer: {reason}")


def _json(body):
    try:
        return json.loads(body)
    except ValueError:
        raise Unavailable("SoundCloud's answer isn't JSON") from None


def signed_expiry(url):
    """When a signed CDN URL stops working (epoch s): its `expires`, else its CloudFront Policy's DateLessThan."""
    q = dict(parse_qsl(urlsplit(url or "").query))
    for key in ("expires", "Expires"):
        if (q.get(key) or "").isdigit() and int(q[key]) > 10 ** 9:
            return int(q[key])
    policy = q.get("Policy") or ""
    if not policy or len(policy) > 4096:
        return None
    try:
        raw = policy.replace("-", "+").replace("_", "=").replace("~", "/")
        doc = json.loads(base64.b64decode(raw + "=" * (-len(raw) % 4)))
        value = int(doc["Statement"][0]["Condition"]["DateLessThan"]["AWS:EpochTime"])
    except (ValueError, KeyError, IndexError, TypeError):
        return None
    return value if value > 10 ** 9 else None


# ---- HLS ----

_ATTR = re.compile(r'([A-Z0-9-]+)=("[^"\r\n]*"|[^",\r\n]*)(?:,|$)')
_BYTERANGE = re.compile(r"^(\d{1,12})(?:@(\d{1,15}))?$")
_EXTINF = re.compile(r"^#EXTINF:(\d{1,5}(?:\.\d{1,9})?)\s*(?:,.*)?$")
_IV = re.compile(r"^0[xX][0-9a-fA-F]{32}$")
# Tags a media playlist may carry, kept as they are (their values are checked where it matters).
_KEPT = ("#EXT-X-VERSION:", "#EXT-X-TARGETDURATION:", "#EXT-X-MEDIA-SEQUENCE:", "#EXT-X-DISCONTINUITY-SEQUENCE:",
         "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-DISCONTINUITY", "#EXT-X-PROGRAM-DATE-TIME:", "#EXT-X-ALLOW-CACHE:",
         "#EXT-X-START:", "#EXT-X-BITRATE:")
# Tags that make a playlist something other than one whole on-demand file: live/low-latency parts, gaps, variable
# substitution (would bypass the URI checks), steering, interstitials, I-frames, and anything only a master may hold.
_REFUSED = ("#EXT-X-PART", "#EXT-X-PRELOAD-HINT", "#EXT-X-RENDITION-REPORT", "#EXT-X-SKIP", "#EXT-X-SERVER-CONTROL",
            "#EXT-X-GAP", "#EXT-X-DEFINE", "#EXT-X-CONTENT-STEERING", "#EXT-X-DATERANGE", "#EXT-X-I-FRAMES-ONLY",
            "#EXT-X-SESSION-KEY", "#EXT-X-SESSION-DATA", "#EXT-X-STREAM-INF", "#EXT-X-I-FRAME-STREAM-INF",
            "#EXT-X-MEDIA:")
_MASTER_TAGS = ("#EXT-X-STREAM-INF:", "#EXT-X-MEDIA:", "#EXT-X-I-FRAME-STREAM-INF:")


def hls_attributes(value):
    """The attribute list of a tag ("A=1,B=\"x\"") as {name: value}; quotes removed. Raises on a malformed or
    repeated attribute."""
    out, pos = {}, 0
    while pos < len(value):
        m = _ATTR.match(value, pos)
        if not m or m.group(1) in out:
            raise UnsupportedStream("Malformed HLS attribute list")
        v = m.group(2)
        out[m.group(1)] = v[1:-1] if v.startswith('"') else v
        pos = m.end()
    return out


def _lines(text):
    if not isinstance(text, str):
        raise UnsupportedStream("HLS playlist isn't text")
    text = text.lstrip("﻿")
    if re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", text):
        raise UnsupportedStream("HLS playlist has control characters")
    lines = [ln.strip() for ln in text.split("\n")]
    if len(lines) > _MAX_SEGMENTS * 4 + 64:
        raise UnsupportedStream("HLS playlist is too long")
    lines = [ln for ln in lines if ln]
    if not lines or lines[0] != "#EXTM3U":
        raise UnsupportedStream("Not an HLS playlist")
    return lines


def is_master(text):
    lines = _lines(text)
    master = any(ln.startswith(_MASTER_TAGS) for ln in lines)
    if master and any(ln.startswith("#EXTINF:") for ln in lines):
        raise UnsupportedStream("HLS playlist is both a master and a media playlist")
    return master


def _audio_codecs(codecs):
    names = [c.strip().lower() for c in (codecs or "").split(",") if c.strip()]
    return all(c.startswith("mp4a.") for c in names)


def master_choice(text, base):
    """The media playlist URL a master playlist names for audio: the DEFAULT (else first) AUDIO rendition with a URI,
    else the highest-bandwidth variant whose CODECS say audio in MP4 (mp4a.*) only. Checked against SoundCloud's CDN."""
    lines = _lines(text)
    renditions, variants, pending = [], [], None
    for ln in lines:
        if ln.startswith("#EXT-X-SESSION-KEY:"):
            if hls_attributes(ln[len("#EXT-X-SESSION-KEY:"):]).get("METHOD", "NONE") != "NONE":
                raise UnsupportedStream("Encrypted SoundCloud stream (session key)")
        elif ln.startswith("#EXT-X-DEFINE"):
            raise UnsupportedStream("HLS variable substitution isn't supported")
        elif ln.startswith("#EXT-X-MEDIA:"):
            a = hls_attributes(ln[len("#EXT-X-MEDIA:"):])
            if a.get("TYPE") == "AUDIO" and a.get("URI"):
                renditions.append(a)
        elif ln.startswith("#EXT-X-STREAM-INF:"):
            pending = hls_attributes(ln[len("#EXT-X-STREAM-INF:"):])
        elif not ln.startswith("#"):
            if pending is None:
                raise UnsupportedStream("HLS master playlist has a URI without a variant")
            try:
                bandwidth = int(pending.get("BANDWIDTH") or 0)
            except ValueError:
                raise UnsupportedStream("HLS variant has a bad BANDWIDTH") from None
            if pending.get("CODECS") and _audio_codecs(pending["CODECS"]) and "RESOLUTION" not in pending:
                variants.append((bandwidth, ln, pending.get("AUDIO")))
            pending = None
    chosen = None
    if renditions:
        chosen = next((r for r in renditions if r.get("DEFAULT") == "YES"), renditions[0])["URI"]
    elif variants:
        chosen = max(variants, key=lambda v: v[0])[1]
    if not chosen:
        raise UnsupportedStream("HLS master playlist has no audio stream")
    url = checked_url(chosen, _HLS_HOST, base=base)
    if not url:
        raise UnsupportedStream("HLS master playlist points off SoundCloud's CDN")
    return url


def _byterange(value, previous_end):
    """(length, offset) of an "n[@o]" byte range; without @o it continues at `previous_end` (None = not allowed)."""
    m = _BYTERANGE.match(value or "")
    if not m:
        raise UnsupportedStream("Bad HLS byte range")
    length = int(m.group(1))
    if m.group(2) is not None:
        offset = int(m.group(2))
    elif previous_end is not None:
        offset = previous_end
    else:
        raise UnsupportedStream("HLS byte range without an offset doesn't follow the same resource")
    if length <= 0 or offset < 0 or length + offset > 2 ** 40:
        raise UnsupportedStream("Bad HLS byte range")
    return length, offset


def normalize_media_playlist(text, base, expected=None):
    """(playlist bytes, info) for one whole on-demand media playlist, rewritten so a player can fetch it from anywhere:
    every segment / EXT-X-MAP / key URI absolute and on SoundCloud's CDN, byte ranges explicit, comments and segment
    titles dropped, every other tag kept. Raises UnsupportedStream unless it ends (EXT-X-ENDLIST), its EXTINF
    durations add up to `expected` seconds (the full track, when given), and any encryption is plain AES-128 with a
    key on SoundCloud's CDN. `info`: segments, duration, encrypted, byteranges, maps, expire."""
    lines = _lines(text)
    out = ["#EXTM3U"]
    segments, total, target, longest = 0, 0.0, None, 0.0
    pending_inf = pending_range = None
    previous = None  # (uri, end) of the last byte-ranged segment, for "n" ranges without an offset
    ended = encrypted = byteranges = False
    maps, uris = 0, []
    for ln in lines[1:]:
        if ended:
            raise UnsupportedStream("HLS playlist goes on after EXT-X-ENDLIST")
        if ln == "#EXTM3U":
            raise UnsupportedStream("Repeated #EXTM3U")
        if ln.startswith("#EXTINF:"):
            m = _EXTINF.match(ln)
            if not m or pending_inf is not None:
                raise UnsupportedStream("Bad HLS segment duration")
            pending_inf = m.group(1)
            seconds = float(pending_inf)
            if not 0 < seconds <= 120:
                raise UnsupportedStream("Bad HLS segment duration")
            out.append(f"#EXTINF:{pending_inf},")
        elif ln.startswith("#EXT-X-BYTERANGE:"):
            if pending_range is not None:
                raise UnsupportedStream("Two byte ranges for one HLS segment")
            pending_range = ln[len("#EXT-X-BYTERANGE:"):]
        elif ln.startswith("#EXT-X-MAP:"):
            a = hls_attributes(ln[len("#EXT-X-MAP:"):])
            if set(a) - {"URI", "BYTERANGE"}:
                raise UnsupportedStream("Unknown EXT-X-MAP attribute")
            uri = checked_url(a.get("URI"), _HLS_HOST, base=base)
            if not uri:
                raise UnsupportedStream("HLS init segment is off SoundCloud's CDN")
            line = f'#EXT-X-MAP:URI="{uri}"'
            if "BYTERANGE" in a:
                length, offset = _byterange(a["BYTERANGE"], 0)
                line += f',BYTERANGE="{length}@{offset}"'
            maps += 1
            if maps > 64:
                raise UnsupportedStream("Too many HLS init segments")
            uris.append(uri)
            out.append(line)
        elif ln.startswith("#EXT-X-KEY:"):
            a = hls_attributes(ln[len("#EXT-X-KEY:"):])
            method = a.get("METHOD")
            if method == "NONE":
                if set(a) != {"METHOD"}:
                    raise UnsupportedStream("Bad EXT-X-KEY")
                out.append("#EXT-X-KEY:METHOD=NONE")
                continue
            if method != "AES-128" or a.get("KEYFORMAT", "identity") != "identity" or \
                    a.get("KEYFORMATVERSIONS", "1") != "1" or set(a) - {"METHOD", "URI", "IV", "KEYFORMAT",
                                                                       "KEYFORMATVERSIONS"}:
                raise UnsupportedStream(f"Unsupported SoundCloud stream encryption ({method or 'unknown'})")
            uri = checked_url(a.get("URI"), _HLS_HOST, base=base)
            if not uri:
                raise UnsupportedStream("HLS key is off SoundCloud's CDN")
            line = f'#EXT-X-KEY:METHOD=AES-128,URI="{uri}"'
            if "IV" in a:
                if not _IV.match(a["IV"]):
                    raise UnsupportedStream("Bad HLS key IV")
                line += f",IV={a['IV']}"
            encrypted = True
            uris.append(uri)
            out.append(line)
        elif ln.startswith("#EXT-X-PLAYLIST-TYPE:"):
            if ln not in ("#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-PLAYLIST-TYPE:EVENT"):
                raise UnsupportedStream("Bad EXT-X-PLAYLIST-TYPE")
            out.append(ln)
        elif ln == "#EXT-X-ENDLIST":
            ended = True
            out.append(ln)
        elif ln.startswith(_REFUSED):
            raise UnsupportedStream(f"Unsupported HLS tag {ln.split(':')[0]}")
        elif ln.startswith("#EXT"):
            if "URI=" in ln or len(ln) > 1024:
                raise UnsupportedStream(f"Unsupported HLS tag {ln.split(':')[0][:40]}")
            if ln.startswith("#EXT-X-TARGETDURATION:"):
                value = ln[len("#EXT-X-TARGETDURATION:"):]
                if not value.isdigit() or not 0 < int(value) <= 120 or target is not None:
                    raise UnsupportedStream("Bad EXT-X-TARGETDURATION")
                target = int(value)
            elif ln.startswith(("#EXT-X-MEDIA-SEQUENCE:", "#EXT-X-DISCONTINUITY-SEQUENCE:", "#EXT-X-VERSION:")):
                if not ln.split(":", 1)[1].isdigit() or len(ln) > 64:
                    raise UnsupportedStream(f"Bad {ln.split(':')[0]}")
            elif not ln.startswith(_KEPT):
                logger.info(f"soundcloud kept an unknown HLS tag {ln.split(':')[0][:40]!r}")
            out.append(ln)
        elif ln.startswith("#"):
            continue  # a comment
        else:
            if pending_inf is None:
                raise UnsupportedStream("HLS segment without a duration")
            uri = checked_url(ln, _HLS_HOST, base=base)
            if not uri:
                raise UnsupportedStream("HLS segment is off SoundCloud's CDN")
            if pending_range is not None:
                length, offset = _byterange(pending_range, previous[1] if previous and previous[0] == uri else None)
                out.append(f"#EXT-X-BYTERANGE:{length}@{offset}")
                previous = (uri, length + offset)
                byteranges = True
            else:
                previous = None
            seconds = float(pending_inf)
            total += seconds
            longest = max(longest, seconds)
            segments += 1
            if segments > _MAX_SEGMENTS or total > _MAX_HLS_DURATION:
                raise UnsupportedStream("HLS playlist is too long")
            uris.append(uri)
            out.append(uri)
            pending_inf = pending_range = None
    if not ended:
        raise UnsupportedStream("HLS playlist doesn't end (live or cut short)")
    if pending_inf is not None or pending_range is not None or not segments:
        raise UnsupportedStream("HLS playlist is incomplete")
    if target is None or math.floor(longest + 0.5) > target + 1:
        raise UnsupportedStream("HLS segments are longer than EXT-X-TARGETDURATION")
    if expected and abs(total - expected) > max(_SLACK_S, expected * _SLACK_RATIO):
        raise UnsupportedStream(f"HLS stream is {total:.1f} s, not the full {expected:.1f} s track")
    expiries = [e for e in map(signed_expiry, uris) if e]
    info = {"segments": segments, "duration": round(total, 3), "encrypted": encrypted, "byteranges": byteranges,
            "maps": maps, "expire": min(expiries) if expiries else None}
    return ("\n".join(out) + "\n").encode("utf-8"), info


def load_hls(url, expected, get):
    """(media playlist URL, playlist bytes, info) for the stream at `url`, following a master playlist's audio choice
    at most _MAX_DEPTH times. `get(url)` returns (final url, text) and is only ever given checked URLs."""
    for _ in range(_MAX_DEPTH + 1):
        url, text = get(url)
        if is_master(text):
            url = master_choice(text, url)
            continue
        body, info = normalize_media_playlist(text, url, expected)
        return url, body, info
    raise UnsupportedStream("HLS playlists nest too deeply")


# ---- tracks ----

def _text(value):
    return value.strip() if isinstance(value, str) else ""


def _ms(value):
    if isinstance(value, bool):
        return None
    try:
        ms = int(value)
    except (TypeError, ValueError, OverflowError):
        return None
    return ms if 0 < ms < 48 * 3600 * 1000 else None


def art_url(url, size=500):
    """SoundCloud's own artwork URL at 67, 300 or 500 px (https on iN.sndcdn.com only), else ""."""
    u = checked_url(re.sub(r"^http://", "https://", url) if isinstance(url, str) else url,
                    lambda h: bool(_ART_HOST.match(h)))
    if not u or "?" in u:
        return ""
    path = urlsplit(u).path
    m = _ART_PATH.match(path)
    if not m:
        return ""
    px = "t67x67" if size <= 67 else "t300x300" if size <= 300 else "t500x500"
    return f"https://{urlsplit(u).hostname}{m.group(1)}-{px}.{m.group(2)}"


def _close(a, b):
    return abs(a - b) <= max(_SLACK_S * 1000, b * _SLACK_RATIO)


def _candidate(tc, track_id, full_ms):
    """One transcoding Reef can play, as {url, protocol, codec, bitrate, mime, master, score}; None otherwise."""
    if not isinstance(tc, dict) or tc.get("snipped") not in (False, None):
        return None
    fmt = tc.get("format") if isinstance(tc.get("format"), dict) else {}
    protocol, mime = fmt.get("protocol"), _text(fmt.get("mime_type")).lower()
    preset = _text(tc.get("preset")).lower()
    if protocol not in ("hls", "progressive") or "preview" in preset or "snip" in preset:
        return None  # cbc/ctr-encrypted-hls are DRM
    url = checked_url(tc.get("url"), _API_HOST)
    m = _STREAM_PATH.fullmatch(urlsplit(url).path) if url and "?" not in url else None
    if not m or m.group(1) != track_id or m.group(2) != protocol:
        return None
    duration = _ms(tc.get("duration"))
    if full_ms and duration and not _close(duration, full_ms):
        return None
    kbps = re.search(r"_(\d{2,3})k", preset)
    bitrate = int(kbps.group(1)) if kbps else None
    master = False
    if mime.startswith("audio/mp4") and ("mp4a" in mime or preset.startswith("aac_")):
        codec = "aac"
    elif mime == "audio/mpeg" and protocol == "progressive":
        codec = "mp3"  # MP3 over HLS is skipped: the same file is always offered progressively
    elif mime in ("audio/mpegurl", "application/vnd.apple.mpegurl") and protocol == "hls" and preset.startswith("abr"):
        codec, master = "aac", True  # an adaptive master; its CODECS decide (master_choice)
    else:
        return None  # Opus, unknown
    # AAC first (iOS plays it natively), a whole file before HLS (works with any player), then bitrate.
    score = (100 if codec == "aac" else 0) + (5 if protocol == "progressive" else 0) + (bitrate or 128) / 10
    if master:
        score -= 60
    return {"url": url, "protocol": protocol, "codec": codec, "bitrate": bitrate, "preset": preset,
            "mime": "audio/mp4" if codec == "aac" else "audio/mpeg", "master": master, "score": score}


def parse_track(track):
    """{id, title, artist, album, duration_ms, art, avatar, isrc, permalink, auth, playable, candidates} of one api-v2
    track, or None when it isn't one. `playable` is False for previews (SNIP / snipped / shorter than the track),
    blocked or not-streamable tracks and tracks with no stream Reef plays (DRM-only, Opus-only)."""
    if not isinstance(track, dict) or track.get("kind", "track") != "track" or isinstance(track.get("id"), bool):
        return None
    tid = track.get("id")
    tid = str(tid) if isinstance(tid, int) else tid
    if not _is_track_id(tid):
        return None
    pub = track.get("publisher_metadata") if isinstance(track.get("publisher_metadata"), dict) else {}
    user = track.get("user") if isinstance(track.get("user"), dict) else {}
    full, duration = _ms(track.get("full_duration")), _ms(track.get("duration"))
    length = full or duration
    playable = (track.get("policy") in _ACCEPTED_POLICIES and track.get("streamable") is not False
                and track.get("access", "playable") in ("playable", None)
                and track.get("state", "finished") in ("finished", None)
                and bool(length) and not (full and duration and not _close(duration, full)))
    media = track.get("media") if isinstance(track.get("media"), dict) else {}
    tcs = media.get("transcodings") if isinstance(media.get("transcodings"), list) else []
    candidates = [c for c in (_candidate(tc, tid, length) for tc in tcs[:32]) if c] if playable else []
    candidates.sort(key=lambda c: -c["score"])
    auth = track.get("track_authorization")
    isrc = re.sub(r"[\s-]", "", _text(pub.get("isrc") or track.get("isrc"))).upper()
    return {
        "id": tid,
        "title": _text(track.get("title")),
        "artist": _text(pub.get("artist")) or _text(user.get("username")),
        "album": _text(pub.get("album_title") or pub.get("release_title")),
        "duration_ms": length,
        "art": art_url(track.get("artwork_url")) or art_url(user.get("avatar_url")),
        "isrc": isrc if re.fullmatch(r"[A-Z]{2}[A-Z0-9]{3}\d{7}", isrc) else "",
        "permalink": checked_url(track.get("permalink_url"), _HOME_HOST) or "",
        "auth": auth if isinstance(auth, str) and 0 < len(auth) <= 2048 else "",
        "playable": bool(candidates),
        "candidates": candidates[:_MAX_CANDIDATES],
    }


class SoundCloud(Source):
    key = "sc"
    name = "SoundCloud"
    can_keep = False  # the generic keep downloads one file; most SoundCloud streams are HLS playlists
    codec_label = "AAC"

    def __init__(self):
        self._tracks = {}  # native id -> (parse_track(...), monotonic time fetched)
        self._cid = None  # (client_id, monotonic expiry)
        self._cid_retry_at = 0.0
        # Bumped by forget()/clear(): an answer asked for before one is still returned to its caller but never
        # remembered, so a slow lookup can't put back a track (or client_id) that was just dropped.
        self._epoch = 0
        self._lock = threading.Lock()
        self._discovery = threading.Lock()  # one client_id discovery at a time

    def enabled(self):
        return bool(settings.get("soundcloud"))

    def describe(self):
        return {**super().describe(), "catalog_only": False, "playback": "direct"}

    def media_url(self, url, base=None, playlist=False):
        """The stream proxy's check (Source.media_url): a progressive file on cf-media.sndcdn.com, or with
        `playlist` an HLS playlist / segment / key URI on the HLS CDN; None for anything else and while off."""
        if not self.enabled():
            return None
        return checked_url(url, _HLS_HOST if playlist else _FILE_HOST, base=base)

    def _require_enabled(self):
        if not self.enabled():
            raise Unavailable("SoundCloud is off")

    # ---- client_id ----

    def _client_id(self):
        self._require_enabled()  # every api-v2 call starts here: a source switched off stops talking at once
        now = time.monotonic()
        with self._lock:
            if self._cid and now < self._cid[1]:
                return self._cid[0]
        with self._discovery:
            with self._lock:
                if self._cid and time.monotonic() < self._cid[1]:
                    return self._cid[0]
                if time.monotonic() < self._cid_retry_at:
                    raise Unavailable("SoundCloud's client_id couldn't be found a moment ago")
                epoch = self._epoch
            try:
                cid = discover_client_id()
            except Exception:
                on = self.enabled()
                with self._lock:
                    # A clear() or a switch-off meanwhile wiped the slate: no back-off left over for later.
                    if on and epoch == self._epoch:
                        self._cid_retry_at = time.monotonic() + _CLIENT_RETRY_S
                raise
            # Switched off while the site was scraped: neither keep the client_id nor let the caller use it.
            self._require_enabled()
            with self._lock:
                if epoch == self._epoch:
                    self._cid = (cid, time.monotonic() + _CLIENT_TTL)
            return cid

    def _drop_client_id(self, cid):
        with self._lock:
            if self._cid and self._cid[0] == cid:
                self._cid = None

    def _api(self, path, params):
        """The parsed answer of one api-v2 GET; a 401/403 drops the client_id and tries once more with a new one."""
        for refreshed in (False, True):
            cid = self._client_id()
            status, _, body, _ = _fetch(f"{API}{path}?{urlencode({**params, 'client_id': cid})}", _API_HOST,
                                        _API_MAX, _API_HEADERS)
            if status in (401, 403) and not refreshed:
                logger.info(f"soundcloud api {path.split('/')[1]} answered {status}: new client_id")
                self._drop_client_id(cid)
                continue
            if status == 404:
                raise Unavailable("SoundCloud has no such track")
            if status != 200:
                raise Unavailable(f"SoundCloud answered {status}")
            return _json(body)
        raise Unavailable("SoundCloud refused its client_id")  # pragma: no cover - the loop returns or raises

    # ---- tracks ----

    def _remember(self, meta, epoch):
        with self._lock:
            if epoch != self._epoch:
                return
            if len(self._tracks) >= _MAX_REMEMBERED:
                self._tracks.clear()
            self._tracks[meta["id"]] = (meta, time.monotonic())

    def _track(self, meta):
        t = {"id": self.track_id(meta["id"]), "title": meta["title"], "channel": meta["artist"],
             "duration": round(meta["duration_ms"] / 1000), "thumb": art_url(meta["art"], 300) or meta["art"],
             "art": meta["art"], "source": self.key, "codec": meta["candidates"][0]["codec"]}
        if meta["album"]:
            t["album"] = meta["album"]
        if meta["isrc"]:
            t["isrc"] = meta["isrc"]
        return t

    def search(self, q, limit=config.SEARCH_LIMIT):
        self._require_enabled()
        limit = max(1, min(int(limit), 50))
        with self._lock:
            epoch = self._epoch
        body = self._api("/search/tracks", {"q": q, "limit": str(limit), "offset": "0", "access": "playable"})
        results = body.get("collection") if isinstance(body, dict) else None
        if not isinstance(results, list):
            raise Unavailable("SoundCloud's search answer has no collection")
        out = []
        for item in results:
            meta = parse_track(item)
            if meta and meta["playable"]:
                self._remember(meta, epoch)
                out.append(self._track(meta))
                if len(out) == limit:
                    break
        return out

    def track(self, native_id, fresh=False):
        """The track's details: remembered (for _TRACK_TTL), else looked up by id. Raises Unavailable, also when the
        source is off or the id isn't a canonical one (before anything remembered is looked at)."""
        self._require_enabled()
        if not _is_track_id(native_id):
            raise Unavailable("Not a SoundCloud track id")
        with self._lock:
            hit = self._tracks.get(native_id)
            epoch = self._epoch
        if hit and not fresh and time.monotonic() - hit[1] < _TRACK_TTL:
            return hit[0]
        meta = parse_track(self._api(f"/tracks/{native_id}", {}))
        if not meta or meta["id"] != native_id:
            raise Unavailable("SoundCloud answered with another track")
        self._remember(meta, epoch)
        return meta

    # ---- streams ----

    def _stream_url(self, meta, cand):
        """The signed CDN URL a transcoding answers with. Raises _Refused on 401/403."""
        cid = self._client_id()
        params = {"client_id": cid, **({"track_authorization": meta["auth"]} if meta["auth"] else {})}
        status, _, body, _ = _fetch(f"{cand['url']}?{urlencode(params)}", _API_HOST, 64 * 1024, _API_HEADERS)
        if status in (401, 403):
            raise _Refused(cid)
        if status != 200:
            raise Unavailable(f"SoundCloud's {cand['preset']} stream answered {status}")
        data = _json(body)
        url = checked_url(data.get("url") if isinstance(data, dict) else None,
                          _FILE_HOST if cand["protocol"] == "progressive" else _HLS_HOST)
        if not url:
            raise UnsupportedStream(f"SoundCloud's {cand['preset']} stream is off its CDN")
        return url

    def _progressive(self, meta, cand, url):
        status, headers, _, final = _fetch(url, _FILE_HOST, 1024, {"Range": "bytes=0-0"}, timeout=_PROBE_TIMEOUT)
        mime = (headers.get("Content-Type") or "").split(";")[0].strip().lower()
        m = re.match(r"^bytes 0-0/(\d{1,12})$", (headers.get("Content-Range") or "").strip())
        if status != 206 or not m or mime != cand["mime"]:
            raise UnsupportedStream(f"SoundCloud's {cand['preset']} file answered {status} {mime or '-'}")
        size, seconds = int(m.group(1)), meta["duration_ms"] / 1000
        if size < seconds * _MIN_BYTES_PER_S:
            raise UnsupportedStream(f"SoundCloud's {cand['preset']} file ({size} B) is shorter than the track")
        return {"url": final, "headers": dict(_HEADERS), "mime": cand["mime"],
                "ext": "m4a" if cand["codec"] == "aac" else "mp3", "duration": seconds, "codec": cand["codec"],
                "bitrate": cand["bitrate"] or round(size * 8 / seconds / 1000), "protocol": "progressive",
                "expire": signed_expiry(final)}

    def _hls(self, meta, cand, url):
        def get(u):
            status, headers, body, final = _fetch(u, _HLS_HOST, _MANIFEST_MAX)
            mime = (headers.get("Content-Type") or "").split(";")[0].strip().lower()
            if status != 200 or mime not in (HLS_MIME, "audio/mpegurl", "audio/x-mpegurl", "application/x-mpegurl"):
                raise UnsupportedStream(f"SoundCloud's playlist answered {status} {mime or '-'}")
            try:
                return final, body.decode("utf-8")
            except UnicodeDecodeError:
                raise UnsupportedStream("SoundCloud's playlist isn't UTF-8") from None

        seconds = meta["duration_ms"] / 1000
        media, body, info = load_hls(url, seconds, get)
        if not info["expire"]:
            raise UnsupportedStream(f"SoundCloud's {cand['preset']} playlist has no known signature expiry")
        if not lasts("hls", info["expire"], info["duration"], time.time()):
            raise UnsupportedStream(f"SoundCloud's {cand['preset']} playlist signatures expire before the track ends")
        return {"url": media, "headers": dict(_HEADERS), "mime": HLS_MIME, "ext": "m3u8", "protocol": "hls",
                "hls_manifest": body, "duration": info["duration"], "codec": cand["codec"],
                "bitrate": cand["bitrate"], "segments": info["segments"], "encrypted": info["encrypted"],
                "expire": info["expire"]}

    def resolve(self, native_id, turn=None):
        """A progressive CDN file or a validated HLS media playlist for the track's best full stream. A 401/403 from
        a stream request refreshes the client_id and the track (its track_authorization) once."""
        self._require_enabled()
        meta = self.track(native_id)
        err = None
        refreshed = False
        while True:
            if not meta["playable"]:
                raise Unavailable("SoundCloud has no full stream Reef can play for this track")
            try:
                for cand in meta["candidates"]:
                    try:
                        url = self._stream_url(meta, cand)
                        if cand["protocol"] == "progressive":
                            return self._progressive(meta, cand, url)
                        return self._hls(meta, cand, url)
                    except Unavailable as e:
                        logger.warning(f"soundcloud id={native_id} preset={cand['preset']}: {e}")
                        err = err or e  # the best candidate's reason is the one worth reporting
            except _Refused as refused:
                if refreshed:
                    raise Unavailable("SoundCloud refused the stream twice") from None
                refreshed = True
                self._drop_client_id(refused.args[0])
                meta = self.track(native_id, fresh=True)
                continue
            raise err or Unavailable("SoundCloud has no full stream for this track right now")

    def forget(self, native_id):
        # The stream failed or the player asked afresh: its track_authorization may be stale, so look it up again.
        with self._lock:
            self._epoch += 1
            self._tracks.pop(native_id, None)

    def clear(self):
        """Drop everything remembered (tracks and the client_id), e.g. when the source is switched off."""
        with self._lock:
            self._epoch += 1
            self._tracks.clear()
            self._cid = None
            self._cid_retry_at = 0.0

    def usable(self, native_id, entry):
        # Fails closed: an entry is reused only while the source is on, for a canonical id, and when it says which
        # kind of stream it is (the streamer's entry has to carry `protocol`, `expire` and `duration`); see lasts().
        if not self.enabled() or not _is_track_id(native_id) or not isinstance(entry, dict):
            return False
        return lasts(entry.get("protocol"), entry.get("expire"), entry.get("duration"), time.time())

    def art(self, native_id, size):
        try:
            url = art_url(self.track(native_id)["art"], size)
        except (Unavailable, requests.RequestException):
            return None
        return ("redirect", url) if url else None

    def info(self, native_id, hint=None):
        try:
            meta = self.track(native_id)
        except (Unavailable, requests.RequestException):
            return {}
        return {"title": meta["title"], "artist": meta["artist"], "album": meta["album"], "art": meta["art"],
                "duration": round(meta["duration_ms"] / 1000), "isrc": meta["isrc"]}


def discover_client_id():
    """The public client_id soundcloud.com's own player uses: in the page, else in one of its last script bundles."""
    status, _, page, _ = _fetch(HOME, _HOME_HOST, _HOME_MAX, {"Accept": "text/html"})
    if status != 200:
        raise Unavailable(f"soundcloud.com answered {status}")
    m = _CLIENT_ID.search(page)
    if m:
        return m.group(1).decode()
    bundles = list(dict.fromkeys(_BUNDLE.findall(page)))
    for src in reversed(bundles[-_BUNDLES_TRIED:]):
        try:
            status, _, js, _ = _fetch(src.decode(), _BUNDLE_HOST, _BUNDLE_MAX, attempts=1)
        except Unavailable:
            continue
        m = _CLIENT_ID.search(js) if status == 200 else None
        if m:
            return m.group(1).decode()
    raise Unavailable("SoundCloud's client_id isn't on its page or in its scripts")


SOURCE = SoundCloud()
