"""Narrow, bounded, ephemeral audio materialization for gateway sources whose answer isn't one playable file
(Tidal's MPEG-DASH today; meant for Amazon/Deezer transforms later). Server side only: nothing here reaches a phone.

What it does, and nothing more:
- fetch: one GET of a CDN URL that the caller's host rule accepts (https, default port, no userinfo/fragment), each
  redirect hop checked against the same rule before it is asked, no cookies, no environment credentials, only the
  caller's plain headers (never a gateway signature); bounded by Content-Length, bytes read, a per-read timeout,
  the operation's deadline, its cancel event and its fence.
- write the bytes into a private per-process directory (0700, under the system temp dir), each file created O_EXCL
  0600 with a random name: nothing from the network, no id, URL, token or key ever names a file.
- run the local, vetted FFmpeg/FFprobe (absolute regular executable files found on PATH or the usual install dirs) as
  an argument list without a shell, with fixed arguments, `file:` inputs restricted by `-protocol_whitelist file`,
  stdin closed, stderr discarded (never logged), a timeout, and the operation's cancel/fence/deadline checked while
  it runs (terminated, then killed, and always reaped).
- keep the finished files in a small bounded store (count, bytes, age) with forget/clear, where publishing checks the
  caller's fence under the store's lock, so a result that lands after a clear()/forget() is deleted, never served.

It is not a cache framework: no persistence across restarts, no sharing between sources, no generic download queue.
"""
import atexit
import hashlib
import json
import logging
import os
import re
import secrets
import shutil
import stat
import subprocess
import tempfile
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass
from http.cookiejar import DefaultCookiePolicy
from urllib.parse import urljoin, urlsplit

import requests

logger = logging.getLogger(__name__)

CHUNK = 64 * 1024
TIMEOUT = (5, 15)          # connect, per read
MAX_REDIRECTS = 3
TOOL_DIRS = ("/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin")
_POLL_S = 0.2              # how often a running tool's cancel/fence/deadline is looked at
_SLOTS = threading.BoundedSemaphore(2)  # transforms running at once in this process, whichever source asks
_DIR_PREFIX = "reef-audio-"
_DIR_NAME = re.compile(r"reef-audio-([1-9][0-9]{0,9})-[A-Za-z0-9_]{1,32}\Z")
_UNSAFE_URL = re.compile(r'[\x00-\x20"\x7f<>\\^`{|}]')


# ---------- errors: fixed texts only (no URL, token, path or tool output) ----------

class AudioError(Exception):
    """A materialization that didn't produce a playable file; `reason` is a short machine word."""
    code = "audio_error"

    def __init__(self, message, reason=""):
        super().__init__(message)
        self.reason = reason or self.code


class Refused(AudioError):
    """Reef refused something it was given (reason: url, redirect, size, status, format, encrypted, duration, ...)."""
    code = "refused"


class FetchFailed(AudioError):
    """The CDN didn't deliver (reason: network, expired (401/403), missing (404/410), status)."""
    code = "fetch_failed"


class ToolMissing(AudioError):
    """FFmpeg/FFprobe isn't installed where Reef looks for it."""
    code = "dependency_missing"


class ToolFailed(AudioError):
    code = "tool_failed"


class Cancelled(AudioError):
    code = "cancelled"


class DeadlineExceeded(AudioError):
    code = "deadline_exceeded"


class Superseded(AudioError):
    """The caller's fence closed (clear, forget or switched off) while this was running; the result was dropped."""
    code = "superseded"


# ---------- limits and the operation budget ----------

@dataclass(frozen=True)
class Limits:
    max_segments: int = 2000                   # Tidal's are ~4 s: 2000 is over 2 h
    max_segment_bytes: int = 32 * 1024 * 1024
    max_total_bytes: int = 1536 * 1024 * 1024  # what the CDN may send for one song, all segments together
    max_output_bytes: int = 1536 * 1024 * 1024
    max_duration_s: float = 2 * 3600
    tool_timeout_s: float = 300


class Budget:
    """One operation's bounds: an absolute monotonic deadline, an optional cancel event and an optional fence
    (a callable that returns False once the operation's result must not be used any more)."""

    def __init__(self, deadline_s, cancel=None, fence=None, monotonic=time.monotonic):
        self._monotonic = monotonic
        self.deadline = monotonic() + float(deadline_s)
        self.cancel = cancel
        self.fence = fence

    def remaining(self):
        return self.deadline - self._monotonic()

    def check(self):
        if self.cancel is not None and self.cancel.is_set():
            raise Cancelled("cancelled")
        if self.fence is not None and not self.fence():
            raise Superseded("superseded")
        if self.remaining() <= 0:
            raise DeadlineExceeded("took too long")

    def timeout(self, per_read=TIMEOUT):
        left = self.remaining()
        if left <= 0:
            raise DeadlineExceeded("took too long")
        return (min(per_read[0], left), min(per_read[1], left))


# ---------- URLs ----------

def host_rule(*suffixes):
    """A host check: a proper subdomain (DNS labels, ASCII lower case) of one of `suffixes`; never the bare suffix,
    never `evil-audio.tidal.com.example`."""
    patterns = [re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+" + re.escape(s) + r"\Z") for s in suffixes]
    return lambda host: isinstance(host, str) and any(p.match(host) for p in patterns)


def checked_url(url, host_ok, base=None):
    """`url` (resolved against `base`) as https on a host `host_ok` accepts, default port, no userinfo or fragment and
    no characters that could break out of a header or a line; else None. Malformed input never raises."""
    if not isinstance(url, str) or not url or len(url) > 4096 or _UNSAFE_URL.search(url):
        return None
    try:
        if base is not None:
            url = urljoin(base, url)
        u = urlsplit(url)
        port = u.port
    except (ValueError, TypeError):
        return None
    host = u.hostname or ""
    if (u.scheme != "https" or not host_ok(host) or port not in (None, 443) or u.username is not None
            or u.password is not None or u.fragment or "@" in u.netloc or not u.path.startswith("/")
            or _UNSAFE_URL.search(url)):
        return None
    return f"https://{host}{u.path}" + (f"?{u.query}" if u.query else "")


def new_session():
    """A CDN session: no cookies kept, no proxy/netrc credentials from the environment."""
    s = requests.Session()
    s.cookies.set_policy(DefaultCookiePolicy(allowed_domains=[]))
    s.trust_env = False
    return s


def content_length(headers):
    raw = (headers.get("Content-Length") or "").strip()
    return int(raw) if re.fullmatch(r"[0-9]{1,15}", raw) else None


def fetch(session, url, host_ok, *, budget, max_bytes, headers=None, sink=None, rng=None, attempts=2, head=False):
    """One bounded GET of a checked CDN URL. Returns (status, response headers, body bytes or None when `sink` took
    them). `sink(chunk)` receives the body as it arrives; with `rng` the request asks for that Range; with `head` only
    the first `max_bytes` are read and the rest is left unread (a probe), otherwise more is refused. Redirects are
    followed by hand (each hop checked first); a dropped connection or a 5xx is retried once (the sink is reset via
    sink.reset() first). Raises Refused / FetchFailed / Cancelled / DeadlineExceeded / Superseded."""
    first = checked_url(url, host_ok)
    if not first:
        raise Refused("refused a URL off the allowed CDN hosts", "url")
    send = {**(headers or {})}
    if rng:
        send["Range"] = rng
    err = None
    for _ in range(attempts):
        budget.check()
        target = first
        try:
            for _hop in range(MAX_REDIRECTS + 1):
                with session.get(target, headers=send, timeout=budget.timeout(), stream=True,
                                 allow_redirects=False) as r:
                    if r.status_code in (301, 302, 303, 307, 308):
                        target = checked_url(r.headers.get("Location"), host_ok, base=target)
                        if not target:
                            raise Refused("the CDN redirected off its allowed hosts", "redirect")
                        budget.check()
                        continue
                    if r.status_code >= 500:
                        err = FetchFailed(f"the CDN answered {r.status_code}", "status")
                        break
                    if r.status_code in (401, 403):
                        raise FetchFailed("the CDN refused the URL (expired)", "expired")
                    if r.status_code in (404, 410):
                        raise FetchFailed("the CDN has no such file", "missing")
                    if r.status_code not in (200, 206) or (r.status_code == 206 and not rng):
                        raise FetchFailed(f"the CDN answered {r.status_code}", "status")  # 206 unasked: a part
                    length = content_length(r.headers)
                    if length is not None and length > max_bytes and not head:
                        raise Refused("the CDN's file is larger than allowed", "size")
                    if sink is not None and hasattr(sink, "reset"):
                        sink.reset()
                    body = bytearray() if sink is None else None
                    got = 0
                    for chunk in r.iter_content(CHUNK):
                        if head and got + len(chunk) >= max_bytes:
                            body += chunk[:max_bytes - got]
                            return r.status_code, r.headers, bytes(body)
                        got += len(chunk)
                        if got > max_bytes:
                            raise Refused("the CDN's file is larger than allowed", "size")
                        if sink is None:
                            body += chunk
                        else:
                            sink(chunk)
                        budget.check()
                    if length is not None and got != length:
                        raise FetchFailed("the CDN's answer ended early", "network")
                    budget.check()  # the fence again at the very end of the body
                    return r.status_code, r.headers, (bytes(body) if body is not None else None)
            else:
                raise Refused("the CDN redirected too many times", "redirect")
        except (requests.ConnectionError, requests.Timeout, requests.exceptions.ChunkedEncodingError) as e:
            err = FetchFailed(f"the CDN connection failed ({type(e).__name__})", "network")
        except requests.RequestException as e:
            # Only the type: a requests error's text carries the URL and so its signature.
            raise FetchFailed(f"the CDN request failed ({type(e).__name__})", "network") from None
    raise err


# ---------- FLAC STREAMINFO (the file's own word on rate, depth and length) ----------

def flac_streaminfo(head):
    """{sample_rate, channels, bits, total_samples, duration} from a FLAC file's first bytes, or None when they are
    not a FLAC stream that starts with a valid STREAMINFO block."""
    if not isinstance(head, (bytes, bytearray)) or len(head) < 42 or head[:4] != b"fLaC":
        return None
    block_type, length = head[4] & 0x7F, int.from_bytes(head[5:8], "big")
    if block_type != 0 or length != 34:
        return None
    b = bytes(head[8:42])
    min_block, max_block = int.from_bytes(b[0:2], "big"), int.from_bytes(b[2:4], "big")
    x = int.from_bytes(b[10:18], "big")
    rate, channels, bits, total = x >> 44, ((x >> 41) & 7) + 1, ((x >> 36) & 31) + 1, x & ((1 << 36) - 1)
    if not 1 <= rate <= 655350 or bits < 4 or min_block < 16 or max_block < min_block:
        return None
    return {"sample_rate": rate, "channels": channels, "bits": bits, "total_samples": total,
            "duration": total / rate if total else None}


# ---------- MP4 boxes (only to refuse encrypted or non-FLAC input before any tool sees it) ----------

_ENCRYPTED_BOXES = (b"encv", b"enca", b"sinf", b"schm", b"tenc", b"pssh", b"senc")
_CONTAINERS = {b"moov", b"trak", b"mdia", b"minf", b"stbl", b"moof", b"traf", b"mvex", b"edts", b"dinf", b"udta"}


def mp4_boxes(data, start=0, end=None, depth=0):
    """Yield (type, payload start, payload end, depth) for the boxes in data[start:end], descending into the usual
    containers and into stsd's sample entries. Raises Refused on a malformed or over-deep box."""
    end = len(data) if end is None else end
    if depth > 8:
        raise Refused("the media's boxes nest too deeply", "format")
    pos = start
    while pos < end:
        if end - pos < 8:
            raise Refused("the media has a truncated box", "format")
        size, kind = int.from_bytes(data[pos:pos + 4], "big"), bytes(data[pos + 4:pos + 8])
        header = 8
        if size == 1:
            if end - pos < 16:
                raise Refused("the media has a truncated box", "format")
            size, header = int.from_bytes(data[pos + 8:pos + 16], "big"), 16
        elif size == 0:
            size = end - pos
        if size < header or pos + size > end or not re.fullmatch(rb"[A-Za-z0-9 _.\-\xa9]{4}", kind):
            raise Refused("the media has a malformed box", "format")
        yield kind, pos + header, pos + size, depth
        if kind in _CONTAINERS:
            yield from mp4_boxes(data, pos + header, pos + size, depth + 1)
        elif kind == b"stsd" and pos + size - (pos + header) >= 8:
            yield from mp4_boxes(data, pos + header + 8, pos + size, depth + 1)
        elif kind in (b"fLaC", b"mp4a", b"enca") and pos + size - (pos + header) >= 28:
            yield from mp4_boxes(data, pos + header + 28, pos + size, depth + 1)
        pos += size


def _only(data, start, end, depth, kind):
    """The (payload start, end) of the one `kind` box directly in data[start:end]; Refused unless there is exactly
    one."""
    found = [(s, e) for k, s, e, d in mp4_boxes(data, start, end, depth) if d == depth and k == kind]
    if len(found) != 1:
        raise Refused("the media isn't one FLAC audio track", "format")
    return found[0]


def check_fmp4_init(data):
    """An fMP4 initialization segment that holds one FLAC audio track and no protection; else Refused."""
    kinds = [k for k, *_ in mp4_boxes(data)]
    if not kinds or kinds[0] != b"ftyp" or b"moov" not in kinds:
        raise Refused("the initialization segment isn't an MP4 header", "format")
    if any(k in _ENCRYPTED_BOXES for k in kinds):
        raise Refused("the media is encrypted; Reef doesn't decrypt it", "encrypted")
    if b"fLaC" not in kinds or b"dfLa" not in kinds:
        raise Refused("the media isn't FLAC", "format")
    # A FLAC entry somewhere isn't enough: FFmpeg reads every track the moov declares, so an AAC or video track
    # muxed beside it could be the one converted. The moov holds exactly one track, a sound track (hdlr "soun")
    # whose stsd has exactly one sample entry, fLaC with its dfLa.
    moov = _only(data, 0, len(data), 0, b"moov")
    mdia = _only(data, *_only(data, *moov, 1, b"trak"), 2, b"mdia")
    hdlr = _only(data, *mdia, 3, b"hdlr")
    if hdlr[1] - hdlr[0] < 12 or data[hdlr[0] + 8:hdlr[0] + 12] != b"soun":
        raise Refused("the media isn't one FLAC audio track", "format")
    stsd = _only(data, *_only(data, *_only(data, *mdia, 3, b"minf"), 4, b"stbl"), 5, b"stsd")
    if stsd[1] - stsd[0] < 8 or int.from_bytes(data[stsd[0] + 4:stsd[0] + 8], "big") != 1:
        raise Refused("the media isn't one FLAC audio track", "format")
    if [k for k, _, _, d in mp4_boxes(data, stsd[0] + 8, stsd[1], 6) if d == 6] != [b"fLaC"]:
        raise Refused("the media isn't one FLAC audio track", "format")
    flac = _only(data, stsd[0] + 8, stsd[1], 6, b"fLaC")
    if flac[1] - flac[0] < 28:
        raise Refused("the media isn't one FLAC audio track", "format")
    _only(data, flac[0] + 28, flac[1], 7, b"dfLa")


def check_fmp4_segment(data):
    """A media segment: moof/mdat (with optional styp/sidx/prft/emsg) and no protection boxes; else Refused."""
    top = [k for k, _, _, d in mp4_boxes(data) if d == 0]
    kinds = [k for k, *_ in mp4_boxes(data)]
    if b"moof" not in top or b"mdat" not in top or any(k not in (b"styp", b"sidx", b"moof", b"mdat", b"prft", b"emsg",
                                                                  b"free") for k in top):
        raise Refused("a media segment isn't an MP4 fragment", "format")
    if any(k in _ENCRYPTED_BOXES for k in kinds):
        raise Refused("the media is encrypted; Reef doesn't decrypt it", "encrypted")


# ---------- local tools ----------

@contextmanager
def slot(budget):
    """One of the process's few transform slots, waited for within the budget."""
    while not _SLOTS.acquire(timeout=_POLL_S):
        budget.check()
    try:
        yield
    finally:
        _SLOTS.release()


def find_tool(name, dirs=TOOL_DIRS):
    """The absolute path of a local executable `name` (PATH first, then the usual install dirs), resolved and
    checked to be a regular executable file; raises ToolMissing otherwise."""
    if name not in ("ffmpeg", "ffprobe"):
        raise ToolMissing(f"{name} isn't a tool Reef runs", "dependency_missing")
    candidates = [shutil.which(name)] + [os.path.join(d, name) for d in dirs]
    for c in candidates:
        if not c or not os.path.isabs(c):
            continue
        real = os.path.realpath(c)
        try:
            st = os.stat(real)
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode) and os.access(real, os.X_OK):
            return real
    raise ToolMissing(f"Reef needs {name} (FFmpeg) on the server to play this: install it, e.g. "
                      f"`brew install ffmpeg` or `apt install ffmpeg`", "dependency_missing")


def run_tool(argv, *, budget, timeout_s, capture_max=0, watch=None, watch_max=None):
    """Run a local tool (argv[0] absolute, from find_tool) without a shell. Every _POLL_S the budget (cancel, fence,
    deadline) and, with `watch`, that file's size against `watch_max` are checked; a failure terminates the process
    (then kills it) and always reaps it. Returns stdout (at most `capture_max` bytes, else Refused)."""
    if not argv or not os.path.isabs(argv[0]):
        raise ToolMissing("tool path isn't absolute", "dependency_missing")
    budget.check()
    limit = min(float(timeout_s), budget.remaining())
    env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    try:
        proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE if capture_max else
                                subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env, close_fds=True,
                                shell=False, start_new_session=True)
    except OSError:
        raise ToolFailed("the audio tool couldn't start", "tool_failed") from None
    started = time.monotonic()
    out = b""
    try:
        while True:
            try:
                got, _ = proc.communicate(timeout=_POLL_S)
                out = got or b""
                break
            except subprocess.TimeoutExpired:
                pass
            budget.check()
            if time.monotonic() - started > limit:
                raise DeadlineExceeded("the audio tool took too long")
            if watch is not None and watch_max is not None:
                try:
                    if os.stat(watch).st_size > watch_max:
                        raise Refused("the converted file is larger than allowed", "size")
                except FileNotFoundError:
                    pass
    except BaseException:
        _stop(proc)
        raise
    if capture_max and len(out) > capture_max:
        raise Refused("the audio tool's answer is too large", "size")
    budget.check()  # the fence once more after the process finished
    if proc.returncode != 0:
        raise ToolFailed(f"the audio tool failed (exit {proc.returncode})", "tool_failed")
    return out


def _stop(proc):
    if proc.poll() is None:
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        except OSError:
            pass
    try:
        proc.communicate(timeout=1)
    except (subprocess.TimeoutExpired, ValueError, OSError):
        pass


def to_flac(src, dst, *, budget, limits, ffmpeg=None):
    """Decode the local fMP4 `src` and encode its first audio stream as a FLAC file `dst` (lossless: the decoded
    samples are re-encoded, so STREAMINFO carries the real length; stream copy would leave it 0). No metadata, no
    other streams. An output over limits.max_output_bytes is refused, never cut short."""
    ffmpeg = ffmpeg or find_tool("ffmpeg")
    argv = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "file",
            "-f", "mp4", "-i", "file:" + src, "-map", "0:a:0", "-vn", "-sn", "-dn", "-map_metadata", "-1",
            "-c:a", "flac", "-threads", "2", "-fs", str(limits.max_output_bytes + 1), "-f", "flac", "-y",
            "file:" + dst]
    run_tool(argv, budget=budget, timeout_s=limits.tool_timeout_s, watch=dst, watch_max=limits.max_output_bytes)
    if os.stat(dst).st_size > limits.max_output_bytes:
        raise Refused("the converted file is larger than allowed", "size")


def probe(path, *, budget, limits, ffprobe=None, fmt="flac"):
    """FFprobe's view of a local file: {codec, sample_rate, bits, channels, duration, format}. Refused when it isn't
    exactly one audio stream of a known length."""
    ffprobe = ffprobe or find_tool("ffprobe")
    argv = [ffprobe, "-v", "error", "-protocol_whitelist", "file", "-f", fmt, "-show_entries",
            "stream=codec_type,codec_name,sample_rate,bits_per_raw_sample,channels:format=duration,format_name",
            "-of", "json", "file:" + path]
    raw = run_tool(argv, budget=budget, timeout_s=min(60, limits.tool_timeout_s), capture_max=64 * 1024)
    try:
        data = json.loads(raw.decode("utf-8"), parse_constant=_no_constant)
        streams, fmt_info = data["streams"], data["format"]
        if not isinstance(streams, list) or len(streams) != 1 or streams[0].get("codec_type") != "audio":
            raise Refused("the converted file isn't one audio stream", "format")
        s = streams[0]
        duration = _decimal(fmt_info.get("duration"))
        out = {"codec": str(s.get("codec_name") or ""), "sample_rate": _decimal(s.get("sample_rate"), integer=True),
               "bits": _decimal(s.get("bits_per_raw_sample"), integer=True), "channels": s.get("channels"),
               "duration": duration, "format": str(fmt_info.get("format_name") or "")}
    except (ValueError, KeyError, TypeError, AttributeError, UnicodeDecodeError):
        raise Refused("FFprobe's answer is unreadable", "format") from None
    if not out["duration"] or out["duration"] > limits.max_duration_s:
        raise Refused("the converted file has no valid length", "duration")
    return out


def _no_constant(name):
    raise ValueError(f"{name} isn't a number")


def _decimal(value, integer=False):
    """A positive finite number from FFprobe's decimal strings; None for anything else (no huge or odd forms)."""
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]{1,9}(?:\.[0-9]{1,9})?", value):
        return None
    n = float(value)
    if n <= 0:
        return None
    if integer:
        return int(n) if n == int(n) else None
    return n


def sha256_file(path, budget=None):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
            if budget is not None:
                budget.check()
    return h.hexdigest()


# ---------- the private directory and the store of finished files ----------

class Store:
    """Finished files for one source, by key. At most `max_files` / `max_bytes`, each for at most `ttl_s`; the
    oldest go first. Nothing touches the disk until the first file is made."""

    def __init__(self, base_dir=None, max_files=4, max_bytes=2 * 1024 ** 3, ttl_s=6 * 3600,
                 monotonic=time.monotonic):
        self._base = base_dir
        self._dir = None
        self._entries = {}   # key -> {"path", "size", "ino", "at"} in insertion (age) order
        self._lock = threading.Lock()
        self._max_files, self._max_bytes, self._ttl = max_files, max_bytes, ttl_s
        self._monotonic = monotonic

    # -- directory --

    def directory(self):
        with self._lock:
            if self._dir is None or not _private_dir_ok(self._dir):
                base = self._base or tempfile.gettempdir()
                _sweep_dead(base)
                self._dir = tempfile.mkdtemp(prefix=f"{_DIR_PREFIX}{os.getpid()}-", dir=base)
                os.chmod(self._dir, 0o700)
                atexit.register(_remove_dir, self._dir)
            return self._dir

    def new_file(self, suffix):
        """(path, fd) of a new empty 0600 file in the private directory, opened O_EXCL|O_NOFOLLOW for writing."""
        if not re.fullmatch(r"\.[a-z0-9]{1,8}", suffix):
            raise ValueError("bad suffix")
        d = self.directory()
        for _ in range(8):
            path = os.path.join(d, secrets.token_hex(16) + suffix)
            try:
                fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
            except FileExistsError:
                continue
            return path, fd
        raise AudioError("couldn't make a private file", "store")

    def discard(self, path):
        if path and self._dir and os.path.dirname(path) == self._dir:
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass

    # -- entries --

    def publish(self, key, path, fence):
        """Make `path` the file for `key` if `fence()` still holds (checked under the lock); otherwise delete it and
        raise Superseded. Returns the file's opaque materialization id (random, names nothing). Older entries over
        the caps are deleted."""
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode) or os.path.dirname(path) != self._dir:
            self.discard(path)
            raise AudioError("the finished file isn't Reef's", "store")
        drop = []
        with self._lock:
            if not fence():
                drop.append(path)
                ok = False
            else:
                ok = True
                old = self._entries.pop(key, None)
                if old:
                    drop.append(old["path"])
                tag = secrets.token_hex(8)
                self._entries[key] = {"path": path, "size": st.st_size, "ino": st.st_ino, "at": self._monotonic(),
                                      "tag": tag}
                drop += self._evict_locked(keep=key)
        for p in drop:
            self.discard(p)
        if not ok:
            raise Superseded("superseded")
        return tag

    def _evict_locked(self, keep=None):
        out = []
        now = self._monotonic()
        for k in [k for k, e in self._entries.items() if now - e["at"] > self._ttl and k != keep]:
            out.append(self._entries.pop(k)["path"])
        while self._entries and (len(self._entries) > self._max_files
                                 or sum(e["size"] for e in self._entries.values()) > self._max_bytes):
            k = next((k for k in self._entries if k != keep), None)
            if k is None:
                break
            out.append(self._entries.pop(k)["path"])
        return out

    def alive(self, key, path, tag=None):
        """True while `path` is still the live, unchanged file for `key` (and, with `tag`, that very publish)."""
        with self._lock:
            e = self._entries.get(key)
            if not e or e["path"] != path or self._monotonic() - e["at"] > self._ttl or (tag is not None
                                                                                        and tag != e["tag"]):
                return False
        try:
            st = os.lstat(path)
        except OSError:
            return False
        return stat.S_ISREG(st.st_mode) and st.st_ino == e["ino"] and st.st_size == e["size"]

    def forget(self, key):
        with self._lock:
            e = self._entries.pop(key, None)
        if e:
            self.discard(e["path"])

    def clear(self):
        with self._lock:
            paths = [e["path"] for e in self._entries.values()]
            self._entries.clear()
        for p in paths:
            self.discard(p)

    def keys(self):
        with self._lock:
            return list(self._entries)


_ENTRY_ID = re.compile(r"[0-9a-f]{16}")


def file_entry_ok(store, key, entry, mimes=("audio/flac",)):
    """The check a server must make before serving a materialized entry: {"file": absolute path this store made
    for `key` and still holds unchanged, "mime" in `mimes`, "ext", "protocol": "file", "materialized": {"id": 16
    hex}}. Anything else (a path from elsewhere, a replaced or deleted file, a URL) is False."""
    if not isinstance(entry, dict) or entry.get("protocol") != "file" or entry.get("mime") not in mimes:
        return False
    path, ext, mat = entry.get("file"), entry.get("ext"), entry.get("materialized")
    if not isinstance(path, str) or not os.path.isabs(path) or not isinstance(ext, str) or not path.endswith("." + ext):
        return False
    if not isinstance(mat, dict) or not isinstance(mat.get("id"), str) or not _ENTRY_ID.fullmatch(mat["id"]):
        return False
    return store.alive(key, path, mat["id"])


def _private_dir_ok(path):
    try:
        st = os.lstat(path)
    except OSError:
        return False
    return stat.S_ISDIR(st.st_mode) and st.st_uid == os.getuid() and stat.S_IMODE(st.st_mode) == 0o700


def _remove_dir(path):
    if _private_dir_ok(path):
        shutil.rmtree(path, ignore_errors=True)


def _sweep_dead(base):
    """Remove private directories this user's earlier, no longer running, Reef processes left behind."""
    try:
        names = os.listdir(base)
    except OSError:
        return
    for name in names:
        m = _DIR_NAME.fullmatch(name)
        if not m or int(m.group(1)) == os.getpid():
            continue
        try:
            os.kill(int(m.group(1)), 0)
            continue  # still running (or not ours to judge)
        except ProcessLookupError:
            pass
        except (PermissionError, OverflowError, OSError):
            continue
        _remove_dir(os.path.join(base, name))


# ---------- the whole segmented download ----------

class _FileSink:
    """Appends to an open fd; reset() rewinds to where this piece began (a retried segment starts over)."""

    def __init__(self, fd, counter, limits):
        self.fd, self.counter, self.limits = fd, counter, limits
        self.start = os.lseek(fd, 0, os.SEEK_CUR)
        self.head = bytearray()
        self.keep_head = 0

    def piece(self, keep_head=0):
        self.start = os.lseek(self.fd, 0, os.SEEK_CUR)
        self.counter["piece_start_total"] = self.counter["total"]
        self.head = bytearray()
        self.keep_head = keep_head

    def reset(self):
        os.lseek(self.fd, self.start, os.SEEK_SET)
        os.ftruncate(self.fd, self.start)
        self.counter["total"] = self.counter.get("piece_start_total", self.counter["total"])
        self.head = bytearray()

    def __call__(self, chunk):
        self.counter["total"] += len(chunk)
        if self.counter["total"] > self.limits.max_total_bytes:
            raise Refused("the song's media is larger than allowed", "size")
        if len(self.head) < self.keep_head:
            self.head += chunk[:self.keep_head - len(self.head)]
        view = memoryview(chunk)
        while view:
            n = os.write(self.fd, view)
            view = view[n:]


def download_file(session, url, host_ok, *, store, budget, limits, suffix, headers=None, max_bytes=None):
    """Download one whole file from a checked CDN URL into a new private file and return (path, size). Bounded by
    `max_bytes` (at most limits.max_total_bytes), the budget and, when the CDN sends one, its Content-Length (a body
    that ends short is refused); a body without a length is read to its end. The caller still validates the media
    itself. On any failure the partial file is deleted."""
    max_bytes = min(max_bytes or limits.max_total_bytes, limits.max_total_bytes)
    path, fd = store.new_file(suffix)
    ok = False
    try:
        sink = _FileSink(fd, {"total": 0}, limits)
        sink.piece()
        status, _, _ = fetch(session, url, host_ok, budget=budget, max_bytes=max_bytes, headers=headers, sink=sink)
        if status != 200:
            raise FetchFailed(f"the CDN answered {status}", "status")
        os.fsync(fd)
        size = os.fstat(fd).st_size
        if not size:
            raise Refused("the CDN's file is empty", "size")
        budget.check()
        ok = True
        return path, size
    finally:
        os.close(fd)
        if not ok:
            store.discard(path)


def download_segments(session, init_url, media_urls, host_ok, *, store, budget, limits, headers=None):
    """Download an fMP4 initialization segment and its media segments, in order, into one new private file and
    return its path. Each segment is checked (no protection boxes, FLAC init) before the next is asked. On any
    failure the partial file is deleted."""
    if not media_urls or len(media_urls) > limits.max_segments:
        raise Refused("the manifest lists too many or no segments", "segments")
    path, fd = store.new_file(".mp4")
    counter = {"total": 0}
    ok = False
    try:
        sink = _FileSink(fd, counter, limits)
        for i, url in enumerate([init_url] + list(media_urls)):
            budget.check()
            sink.piece(keep_head=limits.max_segment_bytes)
            fetch(session, url, host_ok, budget=budget, max_bytes=limits.max_segment_bytes, headers=headers,
                  sink=sink)
            data = bytes(sink.head)
            if i == 0:
                check_fmp4_init(data)
            else:
                check_fmp4_segment(data)
        os.fsync(fd)
        budget.check()
        ok = True
        return path
    finally:
        os.close(fd)
        if not ok:
            store.discard(path)
