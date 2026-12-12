import hashlib
import logging
import math
import os
import re
import stat
import struct
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from http.cookiejar import DefaultCookiePolicy
from urllib.parse import parse_qs, urlsplit

import requests
from flask import Response, jsonify, request
from requests.adapters import HTTPAdapter
from urllib3.exceptions import ProtocolError, ReadTimeoutError

import config
import errors
import sources
import store
import testaudio
from sources.youtube import client_of
from sources.youtube import ydl_options  # noqa: F401  (re-exported for scripts/bench_resolve.py)

logger = logging.getLogger(__name__)

_DEFAULT_TTL = 300   # seconds, for URLs that don't say when they expire
_FILE_TTL = 6 * 3600  # a materialized file's entry: its source's store (gateway_audio.Store) evicts it sooner if needed
_EXPIRY_MARGIN = 60  # stop handing out a signed URL this long before its `expire`
_EXPIRING_S = 30     # an upstream 403 this close to `expire` is plain expiry, not a denial
_CHUNK = 64 * 1024
# Upstream pieces: googlevideo throttles an open-ended `Range: bytes=N-` to ~2x realtime (~32 KB/s for itag 140)
# but serves a bounded `bytes=N-M` of a few MB at full speed, so every client range is fetched as bounded pieces.
_FIRST_SPAN = 2 * 1024 * 1024  # the first piece of a request: small, so the first bytes come fast
_SPAN = 4 * 1024 * 1024        # every later one
_YIELD_S = 30  # longest a prefetch waits for interactive resolves before it extracts anyway
_HEAD_CAP = 512 * 1024  # most bytes held back while waiting for a whole moov
_MP4 = {"audio/mp4", "video/mp4"}
_RESUMES = 5         # reopens of one dropped upstream body
_RESUME_GAP_S = 0.5
_GATING = ("denied", "token", "missing")  # verdicts that change the client set, so a second refresh can help
_REMEMBER = 500      # ids kept in the small per-id maps below
# What a dropped upstream body looks like from iter_content (requests wraps most of urllib3's, not all).
_DROPS = (requests.exceptions.ChunkedEncodingError, requests.ConnectionError, requests.Timeout,
          ProtocolError, ReadTimeoutError)
_RANGE = re.compile(r"\s*bytes\s*=\s*(\d*)\s*-\s*(\d*)\s*$", re.I)
# Entries of a source with a media URL check (Source.media_url, e.g. SoundCloud), see _checked_entry.
_HOPS = 3  # redirects one of its media URLs may take, each Location checked before it is asked
_REDIRECTS = (301, 302, 303, 307, 308)
HLS_MIME = "application/vnd.apple.mpegurl"
_MANIFEST_MAX = 2 * 1024 * 1024
# mime -> ext. `file`: a signed source's materialized FLAC, served from its own private store (_serve_file).
_PROTOCOLS = {"progressive": {"audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/flac": "flac"},
              "hls": {HLS_MIME: "m3u8"}, "file": {"audio/flac": "flac"}}
_BIT_DEPTHS = (8, 16, 24, 32)
_FILE_MAX = 4 * 1024 ** 3     # the most bytes one materialized file may have
_SHA256 = re.compile(r"[0-9a-f]{64}")
_SENT_HEADERS = ("user-agent", "accept", "accept-language", "referer", "origin")  # all such an entry may send
_PRIVATE_HEADERS = ("authorization", "proxy-authorization", "cookie")  # never carried to another host
_PLAYLIST_URI = re.compile(r'URI="([^"]*)"')
_now = time.time     # tests patch these
_sleep = time.sleep


# One keep-alive pool for the upstream media hosts, so Safari's Range requests skip the TLS handshake.
_session = requests.Session()
_adapter = HTTPAdapter(pool_connections=4, pool_maxsize=8, max_retries=1)
_session.mount("https://", _adapter)
_session.mount("http://", _adapter)
session = _session  # also used by downloader's generic (non-yt-dlp) keep path
# The checked sources' media hosts get their own pool, which never keeps or sends a cookie (_checked_get).
_checked_session = requests.Session()
_checked_session.cookies.set_policy(DefaultCookiePolicy(allowed_domains=[]))
_checked_session.trust_env = False  # no .netrc credentials, environment proxies or CA overrides on the media hosts
_checked_session.mount("https://", HTTPAdapter(pool_connections=2, pool_maxsize=4, max_retries=1))

# track id -> {url, headers, mime, ext, duration, client, has_pot, itag, lmt, clen, expire, expires, gen}
# (+ `matched` {id, source, origin, score} for a catalog track: the recording it really plays, see _matched;
# + `protocol`, `checked` (the source key) and, for HLS, `hls_manifest` from a checked source, see _checked_entry;
# + `sgen` for a signed source, and for its materialized file `file`, `file_id`, `bytes`, `sha256`, `materialized`)
_cache = {}
_inflight = {}     # id -> Event, set when the extraction running for that id ends
_queued = set()    # ids handed to the prefetch pool that have not started yet
_fg = {}           # id -> number of /api/stream requests waiting for it to resolve
# id -> generation: bumped by every stored URL and every invalidation, so an extraction that started before
# an invalidation (slow prefetch, 403 refresh, ?fresh=) can't store its now-stale URL over a newer one.
_gen = {}
_served = {}       # id -> ((itag, lmt, clen), matched id) of the file last proxied; a mid-song Range must not switch
# signed source key -> generation, bumped by invalidate_source (a Disconnect, a new connection, a switch-off): nothing
# resolved before it is cached, returned or served after it. Only ever counts up, so an old value never comes back.
_src_gen = {}
_fresh_tokens = {}  # id -> the ?fresh= tokens already acted on (newest last, at most _FRESH_KEEP)
_FRESH_KEEP = 8
_stats = {"hits": 0, "waits": 0, "misses": 0}
_lock = threading.Lock()
_cond = threading.Condition(_lock)
_pool = ThreadPoolExecutor(max_workers=2, thread_name_prefix="reef-prefetch")

last_timing = {}


def _ms(t0):
    return int((time.monotonic() - t0) * 1000)


def _num(v, kind=int):
    try:
        return kind(v)
    except (TypeError, ValueError):
        return None


def _url_meta(url):
    """What a stream URL says about itself: googlevideo's expire/c/pot/itag/lmt/clen/dur, or a CDN's Expires."""
    q = parse_qs(urlsplit(url or "").query)

    def one(*keys):
        return next((q[k][0] for k in keys if q.get(k)), None)

    expire = _num(one("expire", "Expires", "etsp"))
    return {"client": client_of(url), "has_pot": "pot" in q, "itag": one("itag"), "lmt": one("lmt"),
            "clen": _num(one("clen")), "expire": expire if expire and expire > 1e9 else None,
            "dur": _num(one("dur"), float)}


def _remember(d, key, value):
    d.pop(key, None)
    d[key] = value
    if len(d) > _REMEMBER:
        del d[next(iter(d))]


def _usable(track_id, hit, now):
    """A cached entry is reused only while it has not expired, a signed URL will outlive the song (+60 s), and
    its source still accepts it (a gated YouTube client's URL is not)."""
    if hit.get("dead") or hit["expires"] <= now:
        return False
    if hit["expire"] and hit["duration"] and hit["expire"] - now < hit["duration"] + _EXPIRY_MARGIN:
        return False
    key, native = sources.parse(track_id)
    if "sgen" in hit and hit["sgen"] != _src_gen.get(key, 0):
        return False
    src = sources.get(key)
    return src is None or src.usable(native, hit)


def _fresh(track_id):
    hit = _cache.get(track_id)
    return hit if hit and _usable(track_id, hit, _now()) else None


def _may_extract(track_id):
    # A prefetch steps aside while a player is waiting on some other id.
    return not _fg or track_id in _fg


class _Turn:
    """Handed to a source's resolve for background prefetches: step aside while a player waits on another id."""

    def __init__(self, track_id):
        self.track_id = track_id
        self.deadline = time.monotonic() + _YIELD_S

    def wait(self):
        with _cond:
            _cond.wait_for(lambda: _may_extract(self.track_id), timeout=max(0.0, self.deadline - time.monotonic()))

    def should_yield(self):
        if time.monotonic() >= self.deadline:
            return False
        with _lock:
            return not _may_extract(self.track_id)


_MATCH_AUDIO = ("yt", "mc")  # catalog_matching.AUDIO_KEYS: the only sources a catalog track may play from


def _on(src):
    try:
        return bool(src.enabled())
    except Exception:
        return False


def _signed(key):
    """A signed-session source (sources.SIGNED): its resolves are fenced by _src_gen and its files served locally."""
    return key in sources.SIGNED


def _superseded(key):
    return errors.ProviderFailure(key, "source_unavailable", reason="superseded")


def invalidate_source(key):
    """A signed source's connection changed (Disconnect, a new session, switched off): drop every cached entry of its
    tracks, let no extraction running for one store, return or serve what it brings, and stop its bodies (their
    sources' checks fail from here on). Its tracks' histories go too (what was served, the ?fresh= tokens acted on),
    also of ids no longer cached, so a new session starts from none of the old one's. Other sources are untouched.
    Returns how many cached entries went."""
    if not _signed(key):
        raise ValueError("not a signed-session source")
    n = 0
    with _lock:
        _src_gen[key] = _src_gen.get(key, 0) + 1
        for tid in [t for t in {*_cache, *_inflight, *_served, *_fresh_tokens, *_gen} if sources.parse(t)[0] == key]:
            entry = _cache.pop(tid, None)
            if entry is not None:
                entry["dead"] = True
                n += 1
            _inflight.pop(tid, None)
            _served.pop(tid, None)
            _fresh_tokens.pop(tid, None)
            _gen[tid] = _gen.get(tid, 0) + 1
    return n


def _matched(src, native, entry):
    """A catalog track's `matched` {id, source, origin, score}, checked, or None for every other source (whatever its
    entry says). The origin must be this very track; the id a canonical yt/mc id on its own source, which is
    registered, on and not itself a catalog; the score absent or a finite number in [0, 1]. Nothing else of it is kept.
    The source's hooks trust only this (catalog_matching.resolved_from), so a catalog entry without a valid one
    raises instead of being cached or played: it can't say which recording it is."""
    if not getattr(src, "catalog_only", False):
        return None
    m = entry.get("matched")
    if not isinstance(m, dict):
        raise ValueError(f"{src.name}: the stream doesn't say which recording it is")
    mid, key, origin, score = m.get("id"), m.get("source"), m.get("origin"), m.get("score")
    if not isinstance(origin, str) or origin != src.track_id(native) or store.track_id(origin) != origin:
        raise ValueError(f"{src.name}: the stream is for another song")
    if not isinstance(mid, str) or store.track_id(mid) != mid or key not in _MATCH_AUDIO or store.source_of(mid) != key:
        raise ValueError(f"{src.name}: the stream's recording isn't a YouTube or Monochrome song")
    audio = sources.get(key)
    if audio is None or audio.key != key or getattr(audio, "catalog_only", False) or not _on(audio):
        raise ValueError(f"{src.name}: the matched song's source is off")
    if score is not None and (isinstance(score, bool) or not isinstance(score, (int, float))
                              or not 0 <= score <= 1 or not math.isfinite(score)):
        raise ValueError(f"{src.name}: the match has no valid score")
    return {"id": mid, "source": key, "origin": origin, "score": None if score is None else float(score)}


def _extract(track_id, foreground):
    key, native = sources.parse(track_id)
    src = sources.get(key)
    if src is None:
        raise ValueError(f"unknown source {key!r}")
    entry = src.resolve(native, turn=None if foreground else _Turn(track_id))
    matched = _matched(src, native, entry)
    checked = _checked_entry(src, entry) if getattr(src, "media_url", None) is not None else None
    if checked:
        if checked["protocol"] == "file":
            checked = _checked_file(src, native, entry, checked)
        if _signed(key) and not src.usable(native, checked):
            raise ValueError(f"{src.name}: the stream isn't one Reef may use")
        entry = checked
    meta = _url_meta(entry["url"])
    if checked:
        meta["expire"] = checked["expire"]  # the source's own, checked (None: unknown); never a URL parameter
    now = _now()
    out = {
        "url": entry["url"],
        "headers": dict(entry.get("headers") or {}),
        "mime": entry.get("mime"),
        "ext": entry.get("ext"),
        "duration": _num(entry.get("duration"), float) or meta["dur"],
        "codec": entry.get("codec") if isinstance(entry.get("codec"), str) else None,
        "bitrate": _num(entry.get("bitrate"), float),
        "sample_rate": _num(entry.get("sample_rate")),
        "client": meta["client"],
        "has_pot": meta["has_pot"],
        "itag": meta["itag"],
        "lmt": meta["lmt"],
        "clen": meta["clen"],
        "expire": meta["expire"],
        "expires": meta["expire"] - _EXPIRY_MARGIN if meta["expire"] else now + _DEFAULT_TTL,
        "gen": 0,
    }
    if matched:
        out["matched"] = matched
    if checked:
        out.update(protocol=checked["protocol"], checked=src.key, sample_rate=checked["sample_rate"],
                   bit_depth=checked["bit_depth"], channels=checked["channels"])
        if checked["protocol"] == "hls":
            out["hls_manifest"] = checked["hls_manifest"]
        if checked["protocol"] == "file":
            # Nothing to expire: the entry lives as long as the source keeps the file (usable), so a long or paused
            # song never fetches and converts it again.
            out.update({k: checked[k] for k in ("file", "file_id", "bytes", "sha256", "materialized")},
                       expires=now + _FILE_TTL)
    return out


def _number(value, low, high):
    """`value` as a float when it is a real (not bool), finite number in (low, high], else None."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    try:
        value = float(value)
    except OverflowError:  # an int too large for a float
        return None
    return value if math.isfinite(value) and low < value <= high else None


def _check(check, url, base=None, playlist=False):
    """A source's media URL check, called safely: the checked URL, or None (also when the check itself fails)."""
    if not isinstance(url, str):
        return None
    try:
        out = check(url, base=base, playlist=playlist)
    except Exception:
        return None
    return out if isinstance(out, str) and out else None


def _checked_playlist(check, manifest):
    """`manifest` (a source's normalized HLS media playlist) when it is one whole on-demand playlist whose every
    URI (segments, EXT-X-MAP, EXT-X-KEY) is absolute and passes the source's check unchanged; else raises."""
    if not isinstance(manifest, bytes) or not 0 < len(manifest) <= _MANIFEST_MAX:
        raise ValueError("the stream's HLS playlist is missing or too large")
    try:
        text = manifest.decode("utf-8")
    except UnicodeDecodeError:
        raise ValueError("the stream's HLS playlist isn't UTF-8") from None
    if re.search(r"[\x00-\x09\x0b-\x1f\x7f]", text):
        raise ValueError("the stream's HLS playlist has control characters")
    lines = [ln for ln in text.split("\n") if ln]
    if not lines or lines[0] != "#EXTM3U" or lines[-1] != "#EXT-X-ENDLIST" or lines.count("#EXT-X-ENDLIST") != 1:
        raise ValueError("the stream's HLS playlist isn't one whole on-demand playlist")
    segments = 0
    for ln in lines[1:]:
        if ln.startswith("#"):
            uris = _PLAYLIST_URI.findall(ln)
            if ln.count("URI=") != len(uris) or not all(_check(check, u, playlist=True) == u for u in uris):
                raise ValueError("the stream's HLS playlist points off its source's hosts")
        elif _check(check, ln, playlist=True) != ln:
            raise ValueError("the stream's HLS playlist points off its source's hosts")
        else:
            segments += 1
    if not segments:
        raise ValueError("the stream's HLS playlist has no segments")
    return manifest


def _whole(value, low, high):
    """`value` when it is a real int (not bool) in [low, high], else None."""
    return value if isinstance(value, int) and not isinstance(value, bool) and low <= value <= high else None


def _optional(entry, name, check, src):
    """A quality field: None when the entry leaves it out (unknown), `check(value)` when that holds, else raises."""
    value = entry.get(name)
    if value is None:
        return None
    if check(value) is None:
        raise ValueError(f"{src.name}: the stream's {name.replace('_', ' ')} is malformed")
    return value


def _checked_entry(src, entry):
    """The fields kept of a resolve entry from a source with a media URL check, each checked: protocol (hls |
    progressive | file), url (passes the check unchanged; a file has none), headers (_SENT_HEADERS only), mime and ext
    (_PROTOCOLS), duration, expire (epoch s; required for HLS), codec, bitrate, sample_rate, bit_depth and channels
    (each optional, but well-formed when given) and, for HLS, the playlist bytes. Anything else in the entry is
    dropped; anything malformed raises ValueError (whose text never carries the URL). A file entry's own fields are
    checked by _checked_file."""
    if not isinstance(entry, dict):
        raise ValueError(f"{src.name}: the stream isn't an entry")
    protocol = entry.get("protocol")
    if not isinstance(protocol, str) or protocol not in _PROTOCOLS:
        raise ValueError(f"{src.name}: the stream doesn't say whether it is a file or an HLS playlist")
    hls = protocol == "hls"
    url = entry.get("url")
    if protocol == "file":
        if url is not None or not _signed(src.key):
            raise ValueError(f"{src.name}: a local file stream can't come from a URL or from this source")
        url = ""
    elif not isinstance(url, str) or _check(src.media_url, url, playlist=hls) != url:
        raise ValueError(f"{src.name}: the stream URL is off its hosts")
    headers = entry.get("headers") or {}
    if not isinstance(headers, dict) or not all(
            isinstance(k, str) and k.lower() in _SENT_HEADERS and isinstance(v, str) and len(v) <= 512
            and not re.search(r"[\x00-\x1f\x7f]", v) for k, v in headers.items()):
        raise ValueError(f"{src.name}: the stream asks for headers Reef doesn't send")
    mime, ext = entry.get("mime"), entry.get("ext")
    if not isinstance(mime, str) or _PROTOCOLS[protocol].get(mime) != ext:
        raise ValueError(f"{src.name}: the stream's type doesn't match its protocol")
    duration = _number(entry.get("duration"), 0, 48 * 3600)
    if duration is None:
        raise ValueError(f"{src.name}: the stream doesn't say how long it is")
    expire = entry.get("expire")
    if expire is not None or hls:
        expire = _number(expire, 1e9, 1e11)
        if expire is None:
            raise ValueError(f"{src.name}: the stream doesn't say when it expires")
        expire = int(expire)
    if hls != ("hls_manifest" in entry):
        raise ValueError(f"{src.name}: the stream's playlist doesn't match its protocol")
    codec = entry.get("codec")
    codec = codec if isinstance(codec, str) and re.fullmatch(r"[a-z0-9]{1,16}", codec) else None
    if (codec == "flac") != (mime == "audio/flac") and (codec is not None or protocol == "file"):
        raise ValueError(f"{src.name}: the stream's codec doesn't match its type")
    out = {"protocol": protocol, "url": url, "headers": dict(headers), "mime": mime, "ext": ext,
           "duration": duration, "expire": expire, "codec": codec,
           "bitrate": _number(entry.get("bitrate"), 0, 10000),
           "sample_rate": _optional(entry, "sample_rate", lambda v: _whole(v, 8000, 768000), src),
           "bit_depth": _optional(entry, "bit_depth", lambda v: v if _whole(v, 8, 32) in _BIT_DEPTHS else None, src),
           "channels": _optional(entry, "channels", lambda v: _whole(v, 1, 8), src)}
    if hls:
        out["hls_manifest"] = _checked_playlist(src.media_url, entry["hls_manifest"])
    return out


def _checked_file(src, native, entry, checked):
    """A materialized file entry, checked: the source's own (`materialized.source` is this very source) for this very
    id (src.usable: the source's private store still holds that path under that publish tag, unchanged), with its
    size and SHA-256, plus the (device, inode) it has now: every serve opens that very file (_open_file). The path is
    kept for serving only, never shown. Raises ValueError otherwise."""
    mat = entry.get("materialized")
    path, size, digest = entry.get("file"), entry.get("bytes"), entry.get("sha256")
    if not isinstance(mat, dict) or set(mat) != {"id", "source"} or mat["source"] != src.key \
            or not isinstance(mat["id"], str):
        raise ValueError(f"{src.name}: the file isn't this source's")
    if not isinstance(path, str) or not os.path.isabs(path) or os.path.normpath(path) != path \
            or _whole(size, 1, _FILE_MAX) is None or not isinstance(digest, str) or not _SHA256.fullmatch(digest):
        raise ValueError(f"{src.name}: the file entry is malformed")
    out = {**checked, "file": path, "bytes": size, "sha256": digest,
           "materialized": {"id": mat["id"], "source": src.key}}
    if not src.usable(native, out):
        raise ValueError(f"{src.name}: the file isn't this song's live one")
    try:
        st = os.lstat(path)
    except OSError:
        raise ValueError(f"{src.name}: the file is gone") from None
    if not stat.S_ISREG(st.st_mode) or st.st_size != size:
        raise ValueError(f"{src.name}: the file isn't the one the source made")
    out["file_id"] = (st.st_dev, st.st_ino)
    return out


def _resolve(track_id, foreground=True):
    """Return (entry, how), how in hit|wait|miss. Concurrent calls for one id share one extraction. A signed source's
    extraction that its source's generation (invalidate_source) or switch-off overtook raises a superseded
    ProviderFailure: it is never cached nor returned, not even by the stale-retry fallback below."""
    key = sources.parse(track_id)[0]
    signed = _signed(key)
    how = "hit"
    registered = False
    stale = 0
    try:
        while True:
            with _lock:
                hit = _fresh(track_id)
                if hit:
                    _stats[how + "s"] += 1
                    return hit, how
                if foreground and not registered:
                    _fg[track_id] = _fg.get(track_id, 0) + 1
                    registered = True
                ev = _inflight.get(track_id)
                leader = ev is None
                if leader:
                    ev = _inflight[track_id] = threading.Event()
                    gen = _gen.get(track_id, 0)
                    sgen = _src_gen.get(key, 0)
            if not leader:
                how = "wait"
                ev.wait(60)
                continue  # cached now, or the leader failed and this call takes over
            how = "miss"
            try:
                entry = _extract(track_id, foreground)
                live = not signed or _on(sources.get(key))
                with _lock:
                    if signed and (not live or _src_gen.get(key, 0) != sgen):
                        raise _superseded(key)
                    if signed:
                        entry["sgen"] = sgen
                    if _gen.get(track_id, 0) == gen:
                        entry["gen"] = _gen[track_id] = gen + 1
                        now = _now()
                        for k in [k for k, v in _cache.items() if v["expires"] <= now]:
                            del _cache[k]
                            _fresh_tokens.pop(k, None)
                        _cache[track_id] = entry
                        _stats["misses"] += 1
                        return entry, how
                stale += 1
                logger.warning(f"stream id={track_id} dropped a stale resolve (gen {gen})")
                if stale >= 2 or not foreground:
                    entry["gen"] = gen
                    return entry, how
            finally:
                with _lock:
                    if _inflight.get(track_id) is ev:
                        del _inflight[track_id]
                ev.set()
    finally:
        if registered:
            with _cond:
                n = _fg.get(track_id, 0) - 1
                if n > 0:
                    _fg[track_id] = n
                else:
                    _fg.pop(track_id, None)
                _cond.notify_all()


def forget(track_id):
    """Drop whatever is cached for `track_id`'s stream (its file is gone: a deleted kept song's library copy)."""
    _invalidate(track_id)


def _invalidate(track_id, entry=None):
    """Drop the id's cached URL and any in-flight result, and bump its generation. With `entry`, only if
    nobody dropped that entry already (concurrent 403s on one URL refresh it once). True when it acted."""
    with _lock:
        if entry is not None:
            if entry.get("dead"):
                return False
            entry["dead"] = True
            if _cache.get(track_id) is not entry:
                return True  # already replaced (expiry) or being replaced: leave the newer URL alone
        current = _cache.pop(track_id, None)
        if current is not None:
            current["dead"] = True
        _inflight.pop(track_id, None)
        _gen[track_id] = _gen.get(track_id, 0) + 1
        return True


def _verdict(entry, status):
    """Why an upstream refused a resolved URL, from the URL's own params (Flow's StreamDenialClassifier)."""
    if status in (404, 410, 416):
        return "missing"
    if status != 403:
        return "other"
    if not entry.get("expire") or entry["expire"] - _now() <= _EXPIRING_S:
        return "expired"  # no `expire` (not googlevideo): treat as expiry, re-resolve the same way
    return "token" if entry.get("has_pot") else "denied"


def _refresh(track_id, entry, verdict):
    """After `entry` failed upstream: tell its source (YouTube gates the client), drop it, resolve again."""
    key, native = sources.parse(track_id)
    src = sources.get(key)
    if _invalidate(track_id, entry) and src is not None:
        src.failed(native, entry, verdict)
        src.forget(native)
    return _resolve(track_id)


def _ident(entry):
    """(itag, lmt, clen): two URLs with the same triple serve byte-identical files. A checked source's stream without
    them is its (protocol, URL path): the query is only its signature; a materialized file is its (SHA-256, size), so
    a rebuilt identical file resumes mid-song and a changed one doesn't. None when unknown."""
    if entry.get("protocol") == "file":
        return "file", entry.get("sha256"), entry.get("bytes")
    ident = (entry.get("itag"), entry.get("lmt"), entry.get("clen"))
    if any(ident):
        return ident
    if entry.get("checked") and isinstance(entry.get("protocol"), str):
        return entry["protocol"], urlsplit(entry["url"]).path
    return None


def _recording(entry):
    """The matched song a catalog track's entry plays (its `matched` id), else None (every other source)."""
    m = entry.get("matched")
    return m.get("id") if isinstance(m, dict) else None


def _same_file(a, b):
    ia, ib = _ident(a), _ident(b)
    # Sources without format ids (Monochrome, Navidrome) serve one file per track. A catalog track serves its match's
    # file: another match is another recording, even when neither URL has format ids.
    return ia == ib and _recording(a) == _recording(b)


def _changed_under_player(track_id, entry):
    with _lock:
        last = _served.get(track_id)
    if last is None:
        return False
    ident = _ident(entry)
    return last[1] != _recording(entry) or (last[0] is not None and ident is not None and last[0] != ident)


def _take_fresh(track_id, token):
    """True the first time `?fresh=<token>` is seen for an id. A reloaded <audio> repeats its src (and so the
    token) on every Range request, and an older element or a plain probe may interleave with it: a token evicts
    at most once. The last _FRESH_KEEP tokens per id are kept until the id's cache entry expires."""
    if not token:
        return False
    with _lock:
        seen = _fresh_tokens.get(track_id, ())
        if token in seen:
            return False
        _remember(_fresh_tokens, track_id, (*seen, token)[-_FRESH_KEEP:])
        return True


def _warm(track_id):
    with _lock:
        _queued.discard(track_id)
    t0 = time.monotonic()
    try:
        _, how = _resolve(track_id, foreground=False)
        if how != "hit":
            logger.info(f"prefetch id={track_id} cache={how} resolve_ms={_ms(t0)}")
    except Exception as e:
        logger.warning(f"prefetch id={track_id} error={str(e)[:160]!r}")


def prefetch(ids):
    """Warm the resolve cache in the background. Returns how many ids were queued."""
    ids = [tid for tid in ids if not testaudio.covers(sources.parse(tid)[0])]  # test audio: YouTube is never resolved
    todo = []
    with _lock:
        for tid in ids:
            if tid in todo or tid in _queued or tid in _inflight or _fresh(tid):
                continue
            _queued.add(tid)
            todo.append(tid)
    for tid in todo:
        _pool.submit(_warm, tid)
    return len(todo)


class _Refused(errors.StreamError):
    """A checked source's stream Reef won't fetch or serve (source off, URL or redirect off its hosts). Its text
    never carries the URL, whose query is a signature."""

    def __init__(self, message):
        super().__init__("UNKNOWN", message)


def _checker(entry):
    """The media URL check of the registered source a checked entry came from, or None for any other entry. Raises
    _Refused when that source is gone, has no check or is off now (also for an entry resolved while it was on)."""
    key = entry.get("checked")
    if not key:
        return None
    src = sources.get(key)
    check = getattr(src, "media_url", None) if src is not None and src.key == key else None
    if check is None or not _on(src):
        raise _superseded(key) if _signed(key) else _Refused("the stream's source is off")
    if "sgen" in entry:
        with _lock:
            current = entry["sgen"] == _src_gen.get(key, 0)
        if not current:
            raise _superseded(key)
    return check


def _current(entry):
    """Whether a signed entry may still open, read or answer anything: not dropped, its source registered and on,
    its generation unchanged. Every other entry (no `sgen`) is always current: its transport is unchanged."""
    if "sgen" not in entry:
        return True
    key = entry.get("checked")
    src = sources.get(key) if key else None
    if src is None or src.key != key or not _on(src):
        return False
    with _lock:
        return not entry.get("dead") and entry["sgen"] == _src_gen.get(key, 0)


def _checked_get(url, check, headers, live=None):
    """GET a checked source's media URL on the cookie-less pool: `url` and every redirect's Location pass `check`
    before they are asked, at most _HOPS redirects, and Authorization / Cookie headers are dropped when the host
    changes. A failed request raises requests.ConnectionError without the URL in its text. With `live`, a redirect
    is followed only while live() holds (else returns None)."""
    if not isinstance(url, str) or _check(check, url) != url:
        raise _Refused("the stream URL is off its source's hosts")
    target, headers = url, dict(headers)
    for hop in range(_HOPS + 1):
        if hop and live is not None and not live():
            return None
        try:
            up = _checked_session.get(target, headers=headers, stream=True, timeout=(10, 60), allow_redirects=False)
        except requests.RequestException as e:
            raise requests.ConnectionError(f"the stream's host didn't answer ({type(e).__name__})") from None
        if up.status_code not in _REDIRECTS:
            return up
        location = up.headers.get("Location")
        up.close()
        nxt = _check(check, location, base=target)
        if not nxt:
            raise _Refused("the stream redirected off its source's hosts")
        if urlsplit(nxt).hostname != urlsplit(target).hostname:
            headers = {k: v for k, v in headers.items() if k.lower() not in _PRIVATE_HEADERS}
        target = nxt
    raise _Refused("the stream redirected too many times")


def _open(entry, rng=None):
    headers = dict(entry["headers"])
    if rng:
        headers["Range"] = rng
    t0 = time.monotonic()
    check = _checker(entry)
    if check is None:
        upstream = _session.get(entry["url"], headers=headers, stream=True, timeout=(10, 60))
    else:
        upstream = _checked_get(entry["url"], check, headers, live=lambda: _current(entry))
        # A signed source's connection may have changed while the request was out: its answer is not taken.
        if upstream is None or not _current(entry):
            if upstream is not None:
                upstream.close()
            raise _superseded(entry["checked"])
    return upstream, _ms(t0)


def _manifest(track_id, entry, timing):
    """An HLS entry's playlist, as the source normalized it: the player fetches its absolute CDN URIs itself, so
    nothing is asked upstream. Always the whole playlist (200; a Range is ignored), never cached by the client."""
    _checker(entry)  # its source must still be on
    body = entry["hls_manifest"]
    with _lock:
        _remember(_served, track_id, (_ident(entry), _recording(entry)))
    timing.update(status=200, up="manifest", bytes=len(body))
    _log(timing)
    return Response(body, status=200, headers={"Content-Type": HLS_MIME, "Content-Length": str(len(body)),
                                               "Cache-Control": "no-store", "Accept-Ranges": "none"})


def _log(timing):
    global last_timing
    last_timing = timing
    logger.info("stream " + " ".join(f"{k}={v}" for k, v in timing.items() if k != "at"))


def resolve(track_id):
    """The cached stream entry for a track id (shares the proxy's cache and in-flight coalescing)."""
    return _resolve(track_id)[0]


def _clear_cache():
    with _lock:
        n = len(_cache)
        for tid, e in _cache.items():
            e["dead"] = True
            _gen[tid] = _gen.get(tid, 0) + 1
        _cache.clear()
    return {"resolve_cache": n}


sources.youtube.reset_hooks.append(_clear_cache)


def reset_youtube():
    """POST /api/yt/reset: yt-dlp cache dir, YoutubeDL instances, client gates and the resolve cache."""
    return sources.youtube.reset()


def stats():
    """Resolve-cache numbers for /api/health, with the newest entries' client and time left."""
    now = _now()
    with _lock:
        recent = [{"id": tid, "client": e["client"], "itag": e["itag"], "gen": e["gen"], "pot": e["has_pot"],
                   "ttl_s": int(e["expires"] - now), "duration": e["duration"]}
                  for tid, e in list(_cache.items())[-10:]]
        return {"entries": len(_cache), **_stats, "recent": recent}


# YouTube audio itags -> (codec, kbps, Hz), for entries whose source didn't say (fallback resolvers).
_ITAGS = {"139": ("aac", 48, 22050), "140": ("aac", 128, 44100), "141": ("aac", 256, 44100),
          "249": ("opus", 50, 48000), "250": ("opus", 70, 48000), "251": ("opus", 160, 48000),
          "18": ("aac", 96, 44100)}
_EXT_CODEC = {"flac": "flac", "opus": "opus", "webm": "opus", "mp3": "mp3", "m4a": "aac", "ogg": "vorbis"}


def info(track_id):
    """What the resolve cache knows about `track_id`'s stream (Song info, §8.3), or None when it isn't cached.
    Never resolves: no network, no yt-dlp."""
    now = _now()
    with _lock:
        e = _cache.get(track_id)
        if not e or e.get("dead"):
            return None
        key = sources.parse(track_id)[0]
        if "sgen" in e and e["sgen"] != _src_gen.get(key, 0):
            return None
        e = dict(e)
    if _signed(key) and not _on(sources.get(key)):
        return None
    guess = _ITAGS.get(str(e.get("itag") or ""), (None, None, None))
    bitrate = e.get("bitrate") or guess[1]
    codec = e.get("codec") or guess[0] or _EXT_CODEC.get(e.get("ext") or "")
    rate, bits = e.get("sample_rate") or guess[2], e.get("bit_depth")
    # The label says only what the checked entry itself says about its file (never a catalog's best tier).
    quality = f"FLAC {bits}-bit/{rate / 1000:g} kHz" if e.get("checked") and codec == "flac" and bits and rate \
        else None
    return {"client": e.get("client"), "itag": e.get("itag"), "mime": e.get("mime"), "ext": e.get("ext"),
            "codec": codec, "bitrate": round(bitrate) if bitrate else None, "sample_rate": rate,
            "bit_depth": bits, "channels": e.get("channels"), "quality": quality, "duration": e.get("duration"),
            "size": e.get("bytes") if e.get("protocol") == "file" else e.get("clen"),
            "ttl_s": max(0, int(e["expires"] - now))}


# ---------- fragmented MP4 duration fix ----------
# YouTube's m4a (format 140) is fragmented: every sample lives in moof/mdat fragments, yet moov's
# mvhd/tkhd/mdhd still carry the full track duration. Apple's media stack adds that to the fragment
# durations, so iOS Safari reports twice the length and never fires `ended` (the queue stalls).
# Zeroing those fields (as a fragmenter normally writes them) gives the true length; sizes never change.

def _boxes(buf, start, end):
    """Yield (type, body, box_end) for the boxes in buf[start:end]; stops at the first incomplete one."""
    pos = start
    while pos + 8 <= end:
        size, kind = struct.unpack_from(">I4s", buf, pos)
        hdr = 8
        if size == 1:
            if pos + 16 > end:
                return
            size, hdr = struct.unpack_from(">Q", buf, pos + 8)[0], 16
        elif size == 0:
            size = end - pos  # extends to the end of its parent
        if size < hdr or pos + size > end:
            return
        yield kind, pos + hdr, pos + size
        pos += size


# box type -> (offset of the duration field from the box body, per version 0 / 1)
_DUR_AT = {b"mvhd": (16, 24), b"tkhd": (20, 28), b"mdhd": (16, 24)}


def _duration_fields(buf, body, end):
    """(offset, width) of the moov duration fields to zero, or None if any of them is malformed."""
    fields = []

    def visit(kind, body, end):
        if kind in _DUR_AT:
            if body >= end or buf[body] > 1:
                return False
            ver = buf[body]
            at, width = body + _DUR_AT[kind][ver], 8 if ver else 4
            if at + width > end:
                return False
            fields.append((at, width))
        elif kind in (b"trak", b"mdia"):
            return all(visit(*child) for child in _boxes(buf, body, end))
        return True

    return fields if all(visit(*child) for child in _boxes(buf, body, end)) else None


def fix_fragmented_durations(buf):
    """Zero the moov durations of a fragmented MP4 (one with mvex) whose moov is wholly inside buf.

    Anything else (no moov yet, no mvex, malformed) comes back unchanged; the length never changes.
    """
    try:
        for kind, body, end in _boxes(buf, 0, len(buf)):
            if kind != b"moov":
                continue
            if not any(k == b"mvex" for k, _, _ in _boxes(buf, body, end)):
                return buf  # not fragmented: its durations are real
            fields = _duration_fields(buf, body, end)
            if not fields:
                return buf
            out = bytearray(buf)
            for at, width in fields:
                out[at:at + width] = bytes(width)
            return bytes(out)
    except (struct.error, IndexError, TypeError):
        pass
    return buf


def _head_ready(buf):
    """True once buf holds the whole moov, or the file is not one whose moov comes before the media."""
    pos = 0
    while True:
        if pos + 8 > len(buf):
            return False
        size, kind = struct.unpack_from(">I4s", buf, pos)
        hdr = 8
        if size == 1:
            if pos + 16 > len(buf):
                return False
            size, hdr = struct.unpack_from(">Q", buf, pos + 8)[0], 16
        if kind in (b"moof", b"mdat") or (size and size < hdr):
            return True  # media first or garbage: nothing worth waiting for
        if size == 0:
            return False  # runs to EOF; the cap or EOF ends the wait
        pos += size
        if kind == b"moov":
            return pos <= len(buf)


def _patched_head(chunks):
    """Pass chunks through, holding back the start until moov is whole so its durations can be fixed."""
    buf = bytearray()
    it = iter(chunks)
    for chunk in it:
        buf += chunk
        if len(buf) >= _HEAD_CAP or _head_ready(buf):
            break
    if buf:
        yield fix_fragmented_durations(bytes(buf))
    yield from it


def _from_start(upstream):
    if upstream.status_code == 200:
        return True
    m = re.match(r"\s*bytes\s+(\d+)-", upstream.headers.get("Content-Range", ""))
    return upstream.status_code == 206 and m is not None and int(m.group(1)) == 0


def _range_start(rng):
    """First byte a Range header asks for: None without one, -1 for a suffix range (bytes=-N)."""
    m = _RANGE.match(rng or "")
    if not m:
        return None
    return int(m.group(1)) if m.group(1) else -1


def _span(upstream):
    """(first byte, last byte or None, body length or None) of an upstream response; first None = unknown."""
    length = _num(upstream.headers.get("Content-Length"))
    if upstream.status_code == 200:
        return 0, (length - 1 if length else None), length
    m = re.match(r"\s*bytes\s+(\d+)-(\d+)", upstream.headers.get("Content-Range", ""))
    if upstream.status_code == 206 and m:
        return int(m.group(1)), int(m.group(2)), length
    return None, None, length


def _wanted(rng):
    """(first, last or None) of the bytes a client asks for; (0, None) without a Range. None when the range can't
    be fetched in pieces (a suffix `bytes=-N`, a multi-range, garbage, last < first): it goes upstream as is."""
    if not rng:
        return 0, None
    m = _RANGE.match(rng)
    if not m or not m.group(1):
        return None
    first, last = int(m.group(1)), int(m.group(2)) if m.group(2) else None
    return None if last is not None and last < first else (first, last)


def _piece(entry, first, last, span):
    """The upstream Range for a piece starting at `first`: at most `span` bytes, never past the client's `last`
    or the end of the file when the URL says its length (clen)."""
    hi = first + span - 1
    if last is not None:
        hi = min(hi, last)
    clen = entry.get("clen")
    if clen and first < clen:
        hi = min(hi, clen - 1)
    return f"bytes={first}-{hi}"


def _total(upstream):
    """The file length from a 206's `Content-Range: bytes a-b/total`; None when it says `*` or nothing."""
    m = re.match(r"\s*bytes\s+\d+-\d+\s*/\s*(\d+)", upstream.headers.get("Content-Range", ""))
    return int(m.group(1)) if upstream.status_code == 206 and m else None


def _walled(entry, start):
    """REEF_FAKE_WALL: a track's first URL "dies" ~60 s in (clen x 60 / duration), like a walled client."""
    if not config.FAKE_WALL or entry.get("gen") != 1 or not start or start < 0:
        return False
    clen, dur = entry.get("clen"), entry.get("duration")
    return bool(clen and dur) and start > clen * 60 / dur


def _fail(status, block, message):
    resp = jsonify({"error": message, "block": block, "hint": errors.hint(block)})
    resp.status_code = status
    resp.headers["Cache-Control"] = "no-store"
    return resp


class _Body:
    """The response body, fetched upstream piece by piece and surviving drops.

    With `end` (the last byte the client asked for), the bytes after the first upstream response come as bounded
    Range requests of at most _SPAN bytes (see _FIRST_SPAN), opened one after another on the keep-alive session.
    Without it, the first upstream body is the whole body. Either way, a mid-body error or a short piece reopens
    at the next byte (Gyawun's stream_client), up to _RESUMES times per piece, so Safari never sees the cut."""

    def __init__(self, track_id, entry, upstream, end=None):
        self.track_id, self.entry, self.upstream, self.end = track_id, entry, upstream, end
        self.pos, self.last, _ = _span(upstream)  # next byte to send / last byte of the current piece (None: unknown)
        self.sent = 0
        self.pieces = 1
        self.resumes = 0  # reopens of the current piece
        self.reopens = 0  # of all pieces, for the log
        self.closed = False

    def chunks(self):
        # A signed source's body (_current) ends, without another byte, once its connection changes: checked before
        # each read and again on what each read brought, before it is yielded. Other sources never stop here.
        while True:
            if not _current(self.entry):
                return
            try:
                for c in self.upstream.iter_content(_CHUNK):
                    if not _current(self.entry):
                        return
                    if not c:
                        continue
                    over = self.end is not None and self.pos + len(c) > self.end + 1
                    if over:  # the upstream sent past the asked-for end: never more than Content-Length
                        c = c[:self.end + 1 - self.pos]
                    self.sent += len(c)
                    if self.pos is not None:
                        self.pos += len(c)
                    if c:
                        yield c
                    if over or not _current(self.entry):
                        return
                if self.last is None or self.pos > self.last:
                    if self.end is None or self.pos > self.end:
                        return
                    if not self._next():
                        return
                    continue
                err = f"short body (ends before byte {self.pos}, piece runs to {self.last})"
            except _DROPS as e:
                err = f"{type(e).__name__}: {str(e)[:120]}"
            if not self._open_rest(err):
                return

    def _next(self):
        self.last = min(self.pos + _SPAN - 1, self.end)
        self.pieces += 1
        self.resumes = 0
        return self._open_rest(None)

    def _open_rest(self, err):
        """Open the current piece from self.pos on. err None: the planned first open of a new piece; otherwise
        (a drop, a short body, a failed open) each attempt logs, waits _RESUME_GAP_S and counts toward _RESUMES."""
        if self.pos is None:
            logger.warning(f"stream-resume id={self.track_id} can't resume (unknown offset) err={err!r}")
            return False
        at = self.pos
        rng = f"bytes={at}-{'' if self.last is None else self.last}"
        while True:
            if not _current(self.entry):
                err = "the stream's connection changed"
                break
            if err is not None:
                if self.resumes >= _RESUMES:
                    break
                self.resumes += 1
                self.reopens += 1
                logger.info(f"stream-resume id={self.track_id} at={at} try={self.resumes}/{_RESUMES} err={err!r}")
                _sleep(_RESUME_GAP_S)
            self.upstream.close()  # fully read -> its connection goes back to the pool
            try:
                self.upstream = self._reopen(at, rng)
            except errors.StreamError as e:
                err = str(e)
                break  # the refreshed URL is another file (or the fake wall): carrying on would splice two files
            except Exception as e:
                err = f"reopen {type(e).__name__}: {str(e)[:120]}"
                continue
            got = _span(self.upstream)[0]
            if self.upstream.status_code == 206 and got == at:
                return True
            err = f"reopen answered {self.upstream.status_code} at {got}"
        logger.warning(f"stream-resume id={self.track_id} gave up after {self.sent} bytes err={err!r}")
        return False

    def _reopen(self, at, rng):
        if _walled(self.entry, at):
            # REEF_FAKE_WALL: end the body here, so the player's next Range request (past the wall) meets the 403.
            raise errors.StreamError(errors.EXPIRED, f"fake wall at byte {at} (REEF_FAKE_WALL)")
        up, _ = _open(self.entry, rng)
        if up.status_code in (403, 410):
            # The URL died mid-body: a refreshed one may carry on, but only if it serves the same file.
            verdict = _verdict(self.entry, up.status_code)
            up.close()
            new, _ = _refresh(self.track_id, self.entry, verdict)
            if not _same_file(self.entry, new):
                raise errors.StreamError(errors.EXPIRED, "refreshed URL serves a different file")
            self.entry = new
            up, _ = _open(new, rng)
        return up

    def close(self):
        if not self.closed:  # once, whoever comes first: the body's end or the response's close
            self.closed = True
            self.upstream.close()  # fully read -> connection goes back to the pool


# ---------- a signed source's materialized file ----------
# Served from the source's own private store (sources/gateway_audio.Store), never through a URL: the cached entry must
# still be current (not dead, its source on and its generation unchanged), the source must still hold that very file
# for that id (usable), and the descriptor opened (no symlink, no FIFO) must be that private regular file, of that
# size, whose bytes hash to the entry's SHA-256. The same checks run again between every read and what it yields.

_pread = os.pread  # tests patch this


class _FileGone(Exception):
    """The materialized file is no longer the one the entry describes (evicted, cleared, replaced, changed)."""


def _file_current(track_id, entry):
    """Whether `entry` may still serve: not dropped, its source registered and on, its generation current and the
    source still holding this very file for this id."""
    key, native = sources.parse(track_id)
    src = sources.get(key)
    if src is None or src.key != key or not _on(src):
        return False
    with _lock:
        if entry.get("dead") or entry.get("sgen") != _src_gen.get(key, 0):
            return False
    try:
        return bool(src.usable(native, entry))
    except Exception:
        return False


def _private_parent(path):
    try:
        st = os.lstat(os.path.dirname(path))
    except OSError:
        return False
    return stat.S_ISDIR(st.st_mode) and st.st_uid == os.getuid() and stat.S_IMODE(st.st_mode) & 0o077 == 0


def _open_file(track_id, entry):
    """A descriptor of the entry's file, verified (see above); raises _FileGone (descriptor closed) otherwise. Every
    request reads this very descriptor's bytes to the entry's SHA-256 before anything is answered (nothing is
    remembered between requests), so a file changed in place, even to the same size and inode, is refused."""
    path = entry["file"]
    if not _file_current(track_id, entry) or not _private_parent(path):
        raise _FileGone("the file isn't current")
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | getattr(os, "O_CLOEXEC", 0))
    except OSError:
        raise _FileGone("the file can't be opened") from None
    try:
        st = os.fstat(fd)
        ident = (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or stat.S_IMODE(st.st_mode) & 0o077 \
                or (st.st_dev, st.st_ino) != tuple(entry["file_id"]) or st.st_size != entry["bytes"]:
            raise _FileGone("the opened file isn't the source's")
        if not _file_current(track_id, entry):
            raise _FileGone("the file isn't current")
        h = hashlib.sha256()
        pos = 0
        while pos < st.st_size:
            chunk = _pread(fd, min(1024 * 1024, st.st_size - pos), pos)
            if not chunk or not _file_current(track_id, entry):
                raise _FileGone("the file changed while it was checked")
            h.update(chunk)
            pos += len(chunk)
        again = os.fstat(fd)
        if (again.st_dev, again.st_ino, again.st_size, again.st_mtime_ns, again.st_ctime_ns) != ident \
                or h.hexdigest() != entry["sha256"]:
            raise _FileGone("the file's bytes aren't the ones the source made")
        if not _file_current(track_id, entry):  # cleared, evicted or switched off while it was opened
            raise _FileGone("the file isn't current")
        return fd
    except BaseException:
        os.close(fd)
        raise


def _file_range(rng, size):
    """(status, first, last) for a Range header against a `size`-byte file: 200 for none (or one Reef ignores: a
    multi-range, garbage, last < first), 206 for one satisfiable range (a suffix `bytes=-N` included), 416 for one
    that starts past the end (first/last then None)."""
    m = _RANGE.match(rng or "")
    if not rng or not m or not (m.group(1) or m.group(2)) or any(len(g) > 18 for g in m.groups()):
        return 200, 0, size - 1
    if not m.group(1):
        n = int(m.group(2))
        return (416, None, None) if n == 0 else (206, max(0, size - n), size - 1)
    first = int(m.group(1))
    if first >= size:
        return 416, None, None
    last = int(m.group(2)) if m.group(2) else size - 1
    if last < first:
        return 200, 0, size - 1
    return 206, first, min(last, size - 1)


class _FileBody:
    """The bytes first..last of an open, verified file. Before every read and again before yielding what it read,
    the entry must still be current (_file_current): a clear, a switch-off or an eviction ends the body there,
    without another byte. Closed once, whichever comes first: the body ends, or the response is closed (also one
    that was never iterated)."""

    def __init__(self, track_id, entry, fd, first, last):
        self.track_id, self.entry, self.fd = track_id, entry, fd
        self.pos, self.last = first, last
        self.sent = 0
        self._lock = threading.Lock()

    def __iter__(self):
        try:
            while self.pos <= self.last:
                if not _file_current(self.track_id, self.entry):
                    break
                with self._lock:
                    if self.fd is None:
                        break
                    chunk = _pread(self.fd, min(_CHUNK, self.last - self.pos + 1), self.pos)
                if not chunk or not _file_current(self.track_id, self.entry):
                    break
                self.pos += len(chunk)
                self.sent += len(chunk)
                yield chunk
        finally:
            self.close()
            if self.pos <= self.last:
                logger.warning(f"stream-file id={self.track_id} stopped at byte {self.pos} of {self.last + 1}")

    def close(self):
        with self._lock:
            fd, self.fd = self.fd, None
        if fd is not None:
            os.close(fd)


def _serve_file(track_id, entry, rng, mid, timing):
    """Answer one request from a materialized file (200 / 206 / 416, no-store). A file that is gone or changed drops
    the entry and resolves once more: a mid-song Range continues only on a byte-identical rebuild (EXPIRED otherwise);
    a second failure, or a resolve that isn't a file, answers EXPIRED so the player reloads."""
    for attempt in (1, 2):
        try:
            fd = _open_file(track_id, entry)
        except _FileGone as e:
            key, native = sources.parse(track_id)
            if not _file_current(track_id, entry) and _signed(key):
                with _lock:
                    overtaken = entry.get("sgen") != _src_gen.get(key, 0)
                src = sources.get(key)
                if overtaken or src is None or not _on(src):
                    raise _superseded(key) from None
            if attempt == 2:
                timing.update(status=502, file="gone")
                _log(timing)
                return _fail(502, errors.EXPIRED, "the song's file changed; reload it")
            logger.info(f"stream-file id={track_id} refresh ({e})")
            if _invalidate(track_id, entry):
                src = sources.get(key)
                if src is not None:
                    src.forget(native)
            new, timing["cache"] = _resolve(track_id)
            if new.get("protocol") != "file" or (mid and not _same_file(entry, new)):
                timing.update(status=502, swap="refused")
                _log(timing)
                return _fail(502, errors.EXPIRED, "the song's file changed; reload it")
            entry = new
            continue
        break
    size = entry["bytes"]
    status, first, last = _file_range(rng, size)
    headers = {"Content-Type": entry["mime"], "Accept-Ranges": "bytes", "Cache-Control": "no-store"}
    if status == 416:
        os.close(fd)
        headers.update({"Content-Range": f"bytes */{size}", "Content-Length": "0"})
        timing.update(status=416, up="file")
        _log(timing)
        return Response(b"", status=416, headers=headers)
    with _lock:
        _remember(_served, track_id, (_ident(entry), _recording(entry)))
    headers["Content-Length"] = str(last - first + 1)
    if status == 206:
        headers["Content-Range"] = f"bytes {first}-{last}/{size}"
    body = _FileBody(track_id, entry, fd, first, last)
    timing.update(status=status, up="file")
    _log(timing)
    resp = Response(body, status=status, headers=headers, direct_passthrough=True)
    resp.call_on_close(body.close)
    return resp


def proxy(track_id, fresh=None):
    """Proxy one (Range) request for a track. `fresh` (the ?fresh= token) evicts the cached URL first.

    The client's range is fetched upstream as bounded pieces (_FIRST_SPAN, then _SPAN bytes; _Body) and answered
    as one 206 (200 without a Range) for exactly that range. An upstream that ignores Range (200) or doesn't say
    the file length passes through as is.
    Upstream 4xx: classify, gate the client, re-resolve. A mid-song Range (start > 0) only moves to the new URL
    when it serves the same file (itag+lmt+clen); otherwise 502 {block: EXPIRED} so the player reloads.
    """
    key, native = sources.parse(track_id)
    rng = request.headers.get("Range")
    start = _range_start(rng)
    mid = bool(start)  # past byte 0 (or a suffix range): the element is already playing some file
    want = _wanted(rng)

    def first_piece(entry):
        return rng if want is None else _piece(entry, want[0], want[1], _FIRST_SPAN)

    timing = {"id": track_id, "src": key, "cache": "-", "resolve_ms": 0, "ttfb_ms": 0, "status": 0,
              "range": (rng or "-").replace(" ", ""), "up": "-", "retry": 0, "at": int(time.time())}
    t0 = time.monotonic()
    try:
        fresh = _take_fresh(track_id, fresh)
        if fresh:
            timing["fresh"] = 1
            _invalidate(track_id)
            src = sources.get(key)
            if src is not None:
                src.forget(native)
        entry, timing["cache"] = _resolve(track_id)
        timing["resolve_ms"] = _ms(t0)
        timing.update(gen=entry.get("gen"), client=entry.get("client") or "-")
        if _walled(entry, start):
            timing.update(status=403, fake_wall=1)
            _log(timing)
            return _fail(403, errors.EXPIRED, f"fake wall at byte {start} (REEF_FAKE_WALL)")
        if mid and not fresh and _changed_under_player(track_id, entry):
            timing.update(status=502, swap="changed")
            _log(timing)
            return _fail(502, errors.EXPIRED, "the stream now serves a different file; reload it")
        if entry.get("protocol") == "hls":
            return _manifest(track_id, entry, timing)
        if entry.get("protocol") == "file":
            return _serve_file(track_id, entry, rng, mid, timing)
        timing["up"] = (first_piece(entry) or "-").replace(" ", "")
        upstream, timing["ttfb_ms"] = _open(entry, first_piece(entry))
        limit = 1
        while upstream.status_code >= 400 and timing["retry"] < limit:
            verdict = _verdict(entry, upstream.status_code)
            if verdict in _GATING:
                limit = 2  # the client set changes, so a second refresh can land on another client
            upstream.close()
            timing["retry"] += 1
            timing["verdict"] = verdict
            t1 = time.monotonic()
            new, timing["cache"] = _refresh(track_id, entry, verdict)
            timing["resolve_ms"] += _ms(t1)
            if mid and not _same_file(entry, new):
                timing.update(status=502, swap="refused", gen=new.get("gen"), client=new.get("client") or "-")
                _log(timing)
                return _fail(502, errors.EXPIRED, "the stream URL expired mid-song and its replacement is a "
                                                  "different file; reload it")
            if mid:
                timing["swap"] = "same-file"
            entry = new
            timing.update(gen=entry.get("gen"), client=entry.get("client") or "-")
            if entry.get("protocol") == "hls":
                return _manifest(track_id, entry, timing)
            if entry.get("protocol") == "file":
                return _serve_file(track_id, entry, rng, mid, timing)
            timing["up"] = (first_piece(entry) or "-").replace(" ", "")
            upstream, ttfb = _open(entry, first_piece(entry))
            timing["ttfb_ms"] += ttfb
        total = _total(upstream)
        pieces = want is not None and total is not None and _span(upstream)[0] == want[0] < total
        if want is not None and upstream.status_code == 206 and not pieces:
            # No file length (or an odd answer) to fetch the rest in pieces by: ask for the client's range as is.
            upstream.close()
            timing["up"] = (rng or "-").replace(" ", "")
            upstream, ttfb = _open(entry, rng)
            timing["ttfb_ms"] += ttfb
    except Exception as e:
        timing["resolve_ms"] = timing["resolve_ms"] or _ms(t0)
        timing["error"] = repr(str(e)[:160])
        _log(timing)
        raise
    _fence(key, entry, upstream, timing)
    timing["status"] = upstream.status_code
    _log(timing)
    if upstream.status_code >= 400:
        status, verdict = upstream.status_code, _verdict(entry, upstream.status_code)
        upstream.close()
        block = "RATE_LIMITED" if status == 429 else "BOT_WALL" if verdict in ("denied", "token") else "UNKNOWN"
        return _fail(502, block, f"upstream answered {status} ({verdict})")
    with _lock:
        if _ident(entry) or _recording(entry):
            _remember(_served, track_id, (_ident(entry), _recording(entry)))

    out_headers = {
        "Content-Type": entry["mime"] or upstream.headers.get("Content-Type") or "application/octet-stream",
        "Accept-Ranges": "bytes",
        "Cache-Control": "no-store",
    }
    end = None
    if pieces:
        # The answer describes the client's range, whatever pieces it is fetched in.
        first, end = want[0], total - 1 if want[1] is None else min(want[1], total - 1)
        status = 206 if rng else 200
        out_headers["Content-Length"] = str(end - first + 1)
        if rng:
            out_headers["Content-Range"] = f"bytes {first}-{end}/{total}"
    else:
        status = upstream.status_code
        for name in ("Content-Length", "Content-Range"):
            if name in upstream.headers:
                out_headers[name] = upstream.headers[name]

    # Only a body that starts at byte 0 carries moov; every other range passes through untouched.
    is_mp4 = any((m or "").split(";")[0].strip().lower() in _MP4
                 for m in (entry["mime"], upstream.headers.get("Content-Type")))
    fix_head = is_mp4 and _from_start(upstream)
    body = _Body(track_id, entry, upstream, end)

    def generate():
        t1 = time.monotonic()
        try:
            # The head patch sits above the pieces and resumes: they come after it and pass through untouched.
            yield from _patched_head(body.chunks()) if fix_head else body.chunks()
        finally:
            body.close()
            timing.update(bytes=body.sent, pieces=body.pieces, resumes=body.reopens, body_ms=_ms(t1))
            logger.info(f"stream-body id={track_id} range={timing['range']} bytes={body.sent} pieces={body.pieces} "
                        f"resumes={body.reopens} body_ms={timing['body_ms']}")

    _fence(key, entry, upstream, timing)
    chunks = _Closing(generate(), body.close) if "sgen" in entry else generate()
    return Response(chunks, status=status, headers=out_headers, direct_passthrough=True)


class _Closing:
    """A signed source's response body as the WSGI server gets it (direct_passthrough hands it over as is): its
    close() also closes the upstream when the generator never ran (closed before its first chunk, a HEAD)."""

    def __init__(self, chunks, close):
        self._chunks, self._close = chunks, close

    def __iter__(self):
        return self._chunks

    def close(self):
        try:
            self._chunks.close()
        finally:
            self._close()


def _fence(key, entry, upstream, timing):
    """Before a signed source's answer is given: its connection must not have changed (_current), else the upstream
    response is closed and the typed superseded failure (409) answers instead; nothing of it is sent."""
    if "sgen" in entry and not _current(entry):
        upstream.close()
        timing.update(status=409, error="superseded")
        _log(timing)
        raise _superseded(key)
