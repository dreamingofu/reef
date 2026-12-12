"""Tidal direct (`td`): the owner's own TIDAL account linked to Reef through TIDAL's documented public OAuth 2.1
authorization-code flow with PKCE (S256), and one track's official MPEG-DASH manifest from the documented
`GET /v2/trackManifests/{id}` endpoint. No third-party gateway, no vendor SDK, no device login, no client secret.

Component only (docs/sources/tidal_direct.md): nothing registers it yet. One TidalDirect per server, built on a
dedicated private directory (never the signed-session directory) that holds two files:

- config.json  {"version": 1, "client_id": ...} the owner's registered TIDAL app id, written only by write_config()
  (a local configuration step). It is read once per process: after changing it, restart Reef.
- token.json   the linked session (access/refresh token, expiry, a random session id, a hash of the account id),
  bound to the client id, callback, scopes and record version it was made for; or, after TIDAL refused the
  session for good, a tombstone with no secrets. Written only by complete(), a refresh, or that refusal.

Both are owner-only regular files (0600, one link, not a symlink or FIFO) in an owner-only directory (0700),
read through bounded descriptor reads and replaced atomically. Nothing here creates either until the owner
configures the app or completes a Connect.

Hosts, methods and paths are fixed: POST auth.tidal.com/v1/oauth2/token, GET openapi.tidal.com/v2/users/me and
GET openapi.tidal.com/v2/trackManifests/<numeric id>. The bearer token goes only to openapi.tidal.com; the refresh
token and PKCE verifier only to the token endpoint, in the form body. No redirects, no cookies, no proxies or netrc
from the environment, bounded deadlines and bodies, every response closed.

A linked account is authorization only: it never claims full-audio playback. The manifest has to say FULL, carry
no preview reason and no DRM data, be the asked track and format and hold an MPD that sources.tidal.parse_mpd
accepts and that is as long as the song; the actual media is still the source's job to fetch and prove.
Disconnect (clear) forgets the local session only; it does not revoke the grant at TIDAL (no documented revoke
endpoint), which the owner can do from their TIDAL account settings.

Logs carry an operation and a result code, never a code, verifier, token, header, URL query, body or exception text.
"""
import base64
import hashlib
import hmac
import json
import logging
import math
import os
import re
import secrets
import stat
import threading
import time
from http.cookiejar import DefaultCookiePolicy
from urllib.parse import quote, urlencode, urlsplit

import requests

from . import tidal
from .catalog_matching import SourceUnavailable

logger = logging.getLogger(__name__)

PROVIDER = "td"
AUTHORIZE_URL = "https://login.tidal.com/authorize"
TOKEN_URL = "https://auth.tidal.com/v1/oauth2/token"
API = "https://openapi.tidal.com/v2"
CALLBACK = "reef://provider-oauth/td"
SCOPES = ("user.read", "playback")
RECORD_VERSION = 1
CONFIG_FILE = "config.json"
TOKEN_FILE = "token.json"
QUALITY_FORMATS = {"LOSSLESS": "FLAC", "HI_RES_LOSSLESS": "FLAC_HIRES"}
DEADLINE_S = 30
PENDING_TTL_S = 600
REFRESH_MARGIN_S = 60

CLIENT_ID = re.compile(r"[A-Za-z0-9._~-]{8,128}\Z")
STATE = re.compile(r"[A-Za-z0-9_-]{43}\Z")       # 32 random bytes, base64url without padding
_TOKEN_TEXT = re.compile(r"[\x21-\x7e]{1,8192}\Z")  # an opaque token: visible ASCII only
_CODE = re.compile(r"[\x21-\x7e]{1,2048}\Z")
_ACCOUNT_ID = re.compile(r"[A-Za-z0-9_-]{1,64}\Z")
_SCOPE_WORD = re.compile(r"[\x21\x23-\x5b\x5d-\x7e]{1,64}\Z")  # RFC 6749 scope-token
_HEX = re.compile(r"[0-9a-f]{32}\Z|[0-9a-f]{64}\Z")
_DATA_URI = "data:application/dash+xml;base64,"
_EXPIRES_MAX_S = 30 * 86400
_CONNECT_TIMEOUT = 5
_READ_TIMEOUT = 10
_JSON_MAX = 64 * 1024
_MANIFEST_MAX = 2 * 1024 * 1024
_FILE_MAX = 32 * 1024
_USED_STATES = 32
_TERMINAL_GRANT_ERRORS = ("invalid_grant", "invalid_client", "unauthorized_client")
_MANIFEST_403 = ("CLIENT_NOT_ENTITLED", "CONCURRENT_PLAYBACK", "GEO_RESTRICTED", "PREREQUISITE_MISSING",
                 "PURCHASE_REQUIRED")


# ---------- errors (fixed text plus public fields: safe to show and to log) ----------

class TidalDirectError(SourceUnavailable):
    """TIDAL can't do this right now; `code` is the kind, `reason` the machine word why."""
    code = "provider_unavailable"
    retryable = False

    def __init__(self, message, reason="", status=0, retryable=None, retry_after=0):
        super().__init__(message)
        self.provider = PROVIDER
        self.reason = reason or self.code
        self.status = status
        self.retry_after = retry_after
        if retryable is not None:
            self.retryable = retryable

    def to_dict(self):
        return {"provider": self.provider, "code": self.code, "reason": self.reason, "message": str(self),
                "status": self.status, "retryable": self.retryable, "retry_after": self.retry_after}


class SetupRequired(TidalDirectError):
    """The owner hasn't configured a TIDAL app (client id) for this server, or its configuration is unusable."""
    code = "setup_required"


class ConnectionRequired(TidalDirectError):
    """No linked TIDAL session (reason not_connected), or TIDAL refused it for good (reason expired)."""
    code = "connection_required"


class PendingStateError(TidalDirectError):
    """The callback can't be used (reason malformed, no_pending, state_mismatch, expired, replay)."""
    code = "pending_state"


class AuthRefused(TidalDirectError):
    """TIDAL refused the authorization code or the account check: Connect again."""
    code = "auth_refused"


class Superseded(TidalDirectError):
    """A Disconnect, a newer Connect or a refused session made this result stale; it was dropped."""
    code = "superseded"


class Cancelled(TidalDirectError):
    code = "cancelled"
    retryable = True


class DeadlineExceeded(TidalDirectError):
    code = "deadline_exceeded"
    retryable = True


class Unavailable(TidalDirectError):
    """TIDAL is rate limiting, failing or unreachable (reason rate_limited, http_5xx, network)."""
    code = "provider_unavailable"
    retryable = True


class ProtocolError(TidalDirectError):
    """TIDAL's answer isn't the documented shape."""
    code = "protocol_error"


class RequestRefused(TidalDirectError):
    """Reef refused to send or follow something (reason redirect, size, route, argument)."""
    code = "request_refused"


class StoreError(TidalDirectError):
    """The private TIDAL directory or one of its files is unsafe or unreadable (reason store_dir, store_file, ...)."""
    code = "store_error"


class StreamRefused(TidalDirectError):
    """The manifest isn't the song's full, unprotected audio at the asked quality (reason preview, encrypted,
    quality, track, url, manifest, duration, not_flac, segments, unsupported_format, not_entitled, ...)."""
    code = "stream_refused"


# ---------- PKCE and the authorize URL ----------

def _b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def code_challenge(verifier):
    """RFC 7636 S256: base64url(sha256(ascii(verifier))), no padding."""
    return _b64url(hashlib.sha256(verifier.encode("ascii")).digest())


def authorize_url(client_id, state, challenge):
    query = [("response_type", "code"), ("client_id", client_id), ("redirect_uri", CALLBACK),
             ("scope", " ".join(SCOPES)), ("code_challenge_method", "S256"), ("code_challenge", challenge),
             ("state", state)]
    return AUTHORIZE_URL + "?" + urlencode(query, quote_via=quote, safe="")


# ---------- strict JSON and values ----------

def _reject_constant(name):
    raise ValueError(name)


def _unique(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError("duplicate key")
        out[key] = value
    return out


def _loads(raw):
    """A JSON object from UTF-8 bytes: no BOM, no NaN/Infinity, no duplicate keys; None when it isn't one."""
    try:
        value = json.loads(raw.decode("utf-8"), parse_constant=_reject_constant, object_pairs_hook=_unique)
    except (ValueError, UnicodeDecodeError, RecursionError):
        return None
    return value if isinstance(value, dict) else None


def _int(value, lo, hi):
    return value if type(value) is int and lo <= value <= hi else None


def _seconds(value):
    """A caller's duration in seconds (int or float, finite, positive, at most a long song), else None."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if isinstance(value, int) and not 0 < value <= tidal._MAX_SONG_S:
        return None
    value = float(value)
    return value if math.isfinite(value) and 0 < value <= tidal._MAX_SONG_S else None


def _retry_after(value):
    return int(value) if isinstance(value, str) and re.fullmatch(r"[0-9]{1,4}", value.strip()) \
        and int(value) <= 3600 else 0


def _iso(ns):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ns // 1_000_000_000)) if ns else ""


def _digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def parse_token(raw, *, need_refresh):
    """The fields of a token endpoint answer, checked: token_type Bearer (any case, RFC 6749 7.1), a bounded
    visible-ASCII access token, a bounded integer expires_in, a refresh token (required on code exchange; on a
    refresh an absent one keeps the old, a present malformed one refuses the whole answer) and, when TIDAL names
    the granted scope, every scope Reef asked for. A missing scope means the requested scopes (RFC 6749 5.1)."""
    body = _loads(raw)
    if body is None:
        raise ProtocolError("TIDAL's token answer isn't a JSON object", reason="token")
    token_type, access = body.get("token_type"), body.get("access_token")
    if not isinstance(token_type, str) or token_type.lower() != "bearer":
        raise ProtocolError("TIDAL's token isn't a Bearer token", reason="token_type")
    if not isinstance(access, str) or not _TOKEN_TEXT.match(access):
        raise ProtocolError("TIDAL's access token is malformed", reason="token")
    expires = _int(body.get("expires_in"), 1, _EXPIRES_MAX_S)
    if expires is None:
        raise ProtocolError("TIDAL's token lifetime is malformed", reason="token_expiry")
    refresh = body.get("refresh_token")
    if "refresh_token" not in body and need_refresh or "refresh_token" in body and \
            (not isinstance(refresh, str) or not _TOKEN_TEXT.match(refresh)):
        raise ProtocolError("TIDAL's refresh token is malformed", reason="refresh_token")
    if "scope" in body:
        scope = body["scope"]
        words = scope.split(" ") if isinstance(scope, str) else None
        if words is None or len(scope) > 1024 or not all(_SCOPE_WORD.match(w) for w in words) \
                or not set(SCOPES) <= set(words):
            raise ProtocolError("TIDAL didn't grant the scopes Reef asked for", reason="scope")
    return {"access_token": access, "refresh_token": refresh, "expires_in": expires}


def parse_account(raw):
    """The account id of a JSON:API `users` document (GET /users/me), else ProtocolError. Nothing else is kept."""
    body = _loads(raw)
    data = body.get("data") if body is not None else None
    if not isinstance(data, dict) or data.get("type") != "users" or not isinstance(data.get("id"), str) \
            or not _ACCOUNT_ID.match(data["id"]):
        raise ProtocolError("TIDAL's account answer isn't a user", reason="account")
    return data["id"]


def _grant_error(raw):
    """The OAuth error word of a token endpoint refusal when it is one Reef acts on, else ""."""
    body = _loads(raw)
    error = body.get("error") if body is not None else None
    return error if error in _TERMINAL_GRANT_ERRORS or error == "invalid_request" else ""


def _api_error(raw):
    """The documented error code of a JSON:API error answer (first error), else ""."""
    body = _loads(raw)
    errors = body.get("errors") if body is not None else None
    code = errors[0].get("code") if isinstance(errors, list) and errors and isinstance(errors[0], dict) else None
    return code if isinstance(code, str) and re.fullmatch(r"[A-Z_]{1,40}", code) else ""


def parse_manifest(raw, track_id, quality, expected_s):
    """The info for one official trackManifests answer: exact track, FULL presentation, no preview reason, no DRM
    data (present in any form is refused), the asked format only, a bounded base64 DASH data URI whose MPD
    sources.tidal.parse_mpd accepts and whose length is the song's. Returns parse_mpd's dict plus the claims."""
    fmt = QUALITY_FORMATS[quality]
    body = _loads(raw)
    data = body.get("data") if body is not None else None
    if not isinstance(data, dict) or not isinstance(data.get("attributes"), dict):
        raise ProtocolError("TIDAL's manifest answer isn't a track manifest", reason="manifest_shape")
    if data.get("type") != "trackManifests" or data.get("id") != track_id:
        raise StreamRefused("TIDAL's manifest is for another resource", reason="track")
    attrs = data["attributes"]
    if "drmData" in attrs:
        raise StreamRefused("TIDAL's stream is protected; Reef doesn't decrypt it", reason="encrypted")
    if "previewReason" in attrs or attrs.get("trackPresentation") != "FULL":
        raise StreamRefused("TIDAL gave a preview, not the full track", reason="preview")
    if attrs.get("formats") != [fmt]:
        raise StreamRefused("TIDAL's manifest isn't the asked format", reason="unsupported_format")
    uri = attrs.get("uri")
    if not isinstance(uri, str) or not uri.startswith(_DATA_URI) or len(uri) > _MANIFEST_MAX:
        raise StreamRefused("TIDAL's manifest isn't an inline DASH document", reason="manifest")
    try:
        text = base64.b64decode(uri[len(_DATA_URI):], validate=True).decode("utf-8")
    except (ValueError, UnicodeDecodeError):
        raise StreamRefused("TIDAL's DASH document isn't valid base64 UTF-8", reason="manifest") from None
    try:
        info = tidal.parse_mpd(text)
    except tidal.StreamRefused as e:
        raise StreamRefused(f"TIDAL's DASH document was refused ({e.reason})", reason=e.reason) from None
    ok, why = tidal.full_length(info["duration"], expected_s)
    if not ok:
        raise StreamRefused("TIDAL's stream isn't the song's full length", reason=why)
    rate = info.get("sample_rate")
    if quality == "LOSSLESS" and rate and rate > 48000:
        raise StreamRefused("TIDAL's stream isn't CD quality", reason="quality")
    return {**info, "quality": quality, "format": fmt, "presentation": "FULL", "drm": False}


# ---------- private files ----------

def _open_dir(path, create):
    """An fd for the dedicated directory: a real directory (not a symlink), ours, no group/other access. None when
    it doesn't exist and `create` is False. A directory with a wrong mode is refused, never repaired."""
    if create:
        try:
            os.mkdir(path, 0o700)
            os.chmod(path, 0o700, follow_symlinks=False)  # the umask may have taken bits; 0700 exactly
        except FileExistsError:
            pass
        except OSError:
            raise StoreError("TIDAL's private directory can't be created", reason="store_dir") from None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except FileNotFoundError:
        return None
    except OSError:
        raise StoreError("TIDAL's private directory isn't a safe directory", reason="store_dir") from None
    st = os.fstat(fd)
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid() or st.st_mode & 0o077:
        os.close(fd)
        raise StoreError("TIDAL's private directory has unsafe ownership or permissions", reason="store_dir")
    return fd


def _read(path, name):
    """The bytes of one private file, or None when it (or the directory) doesn't exist. Refuses a symlink, FIFO,
    device, hard-linked, foreign, group/other-accessible or oversized file."""
    dir_fd = _open_dir(path, create=False)
    if dir_fd is None:
        return None
    try:
        try:
            # A FIFO is refused before it is opened (opening one for reading waits for a writer); O_NONBLOCK
            # covers one swapped in after this check, and fstat below decides.
            if not stat.S_ISREG(os.stat(name, dir_fd=dir_fd, follow_symlinks=False).st_mode):
                raise StoreError("TIDAL's private file isn't a regular file", reason="store_file")
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=dir_fd)
        except FileNotFoundError:
            return None
        except OSError:
            raise StoreError("TIDAL's private file isn't a regular file", reason="store_file") from None
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or st.st_mode & 0o077 \
                    or st.st_nlink != 1 or st.st_size > _FILE_MAX:
                raise StoreError("TIDAL's private file has unsafe ownership, permissions, links or size",
                                 reason="store_file")
            raw = b""
            while len(raw) <= _FILE_MAX:
                chunk = os.read(fd, _FILE_MAX + 1 - len(raw))
                if not chunk:
                    break
                raw += chunk
        finally:
            os.close(fd)
    finally:
        os.close(dir_fd)
    if len(raw) > _FILE_MAX:
        raise StoreError("TIDAL's private file is too large", reason="store_file")
    return raw


def _write(path, name, data):
    """Atomic owner-only write: a fresh O_EXCL temp file set to exactly 0600, fsync, rename over, fsync the dir."""
    dir_fd = _open_dir(path, create=True)
    temp = f".{name}.{secrets.token_hex(8)}.tmp"
    try:
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600,
                     dir_fd=dir_fd)
        try:
            os.fchmod(fd, 0o600)
            view = memoryview(data)
            while view:
                view = view[os.write(fd, view):]
            os.fsync(fd)
        finally:
            os.close(fd)
        os.rename(temp, name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
        os.fsync(dir_fd)
    except OSError:
        try:
            os.unlink(temp, dir_fd=dir_fd)
        except OSError:
            pass
        raise StoreError("TIDAL's private file can't be written", reason="store_write") from None
    finally:
        os.close(dir_fd)


def _remove(path, name):
    dir_fd = _open_dir(path, create=False)
    if dir_fd is None:
        return
    try:
        os.unlink(name, dir_fd=dir_fd)
        os.fsync(dir_fd)
    except FileNotFoundError:
        pass
    except OSError:
        raise StoreError("TIDAL's private file can't be removed", reason="store_write") from None
    finally:
        os.close(dir_fd)


def write_config(state_dir, client_id):
    """Save the owner's TIDAL app client id (the local configuration step; a public PKCE client has no secret).
    Creates the private directory when needed. A running server keeps its configuration: restart it after."""
    if not isinstance(client_id, str) or not CLIENT_ID.match(client_id.strip()):
        raise SetupRequired("That isn't a TIDAL client id", reason="config_invalid")
    data = json.dumps({"version": RECORD_VERSION, "client_id": client_id.strip()}, sort_keys=True).encode()
    _write(os.fspath(state_dir), CONFIG_FILE, data)


def configure_from_stream(state_dir, stream):
    """For a local CLI: read the client id as one line from `stream` (a TTY or stdin, never argv or the
    environment) and save it. Returns nothing about the value."""
    write_config(state_dir, stream.readline(256).strip())


def _parse_config(raw):
    body = _loads(raw)
    if body is None or set(body) != {"version", "client_id"} or body["version"] != RECORD_VERSION \
            or not isinstance(body["client_id"], str) or not CLIENT_ID.match(body["client_id"]):
        raise SetupRequired("TIDAL's configuration is malformed", reason="config_invalid")
    return body["client_id"]


class _Record:
    """token.json: a live session, or a tombstone (dead, no secrets) of one TIDAL refused for good."""
    __slots__ = ("client_id", "callback", "scopes", "session", "access", "refresh", "expires_ns", "account",
                 "dead")

    def __init__(self, client_id, session, access="", refresh="", expires_ns=0, account="", dead=False,
                 callback=CALLBACK, scopes=" ".join(SCOPES)):
        self.client_id, self.callback, self.scopes, self.session = client_id, callback, scopes, session
        self.access, self.refresh, self.expires_ns, self.account, self.dead = \
            access, refresh, expires_ns, account, dead

    def __repr__(self):  # never a token
        return f"_Record(session={self.session[:8]}..., dead={self.dead})"

    def bound_to(self, client_id):
        return self.client_id == client_id and self.callback == CALLBACK and self.scopes == " ".join(SCOPES)

    def live(self):
        return not self.dead and bool(self.access and self.refresh)

    def tombstone(self):
        return _Record(self.client_id, self.session, dead=True)

    def encode(self):
        fields = {"version": RECORD_VERSION, "client_id": self.client_id, "callback": self.callback,
                  "scopes": self.scopes, "session": self.session, "dead": self.dead}
        if not self.dead:
            fields.update(access_token=self.access, refresh_token=self.refresh, expires_at_ns=self.expires_ns,
                          account=self.account)
        return json.dumps(fields, sort_keys=True).encode()

    @classmethod
    def decode(cls, raw):
        body = _loads(raw)
        if body is None or body.get("version") != RECORD_VERSION:
            raise ValueError("record")
        base = {"version", "client_id", "callback", "scopes", "session", "dead"}
        strings = ("client_id", "callback", "scopes", "session")
        if not all(isinstance(body.get(k), str) for k in strings) or type(body.get("dead")) is not bool \
                or not _HEX.match(body["session"]):
            raise ValueError("record")
        if body["dead"]:
            if set(body) != base:
                raise ValueError("record")
            return cls(body["client_id"], body["session"], dead=True, callback=body["callback"],
                       scopes=body["scopes"])
        if set(body) != base | {"access_token", "refresh_token", "expires_at_ns", "account"}:
            raise ValueError("record")
        access, refresh, account = body["access_token"], body["refresh_token"], body["account"]
        expires = _int(body["expires_at_ns"], 1, 2 ** 63 - 1)
        if not all(isinstance(t, str) and _TOKEN_TEXT.match(t) for t in (access, refresh)) or expires is None \
                or not isinstance(account, str) or not _HEX.match(account):
            raise ValueError("record")
        return cls(body["client_id"], body["session"], access, refresh, expires, account,
                   callback=body["callback"], scopes=body["scopes"])


# ---------- one bounded operation ----------

class _Op:
    def __init__(self, cancel, deadline_s, monotonic):
        if isinstance(deadline_s, bool) or not isinstance(deadline_s, (int, float)) \
                or not (math.isfinite(deadline_s) and 0 < deadline_s <= 300):
            raise RequestRefused("Reef refused the TIDAL request", reason="argument")
        self.cancel = cancel
        self.monotonic = monotonic
        self.end = monotonic() + deadline_s

    def remaining(self):
        return self.end - self.monotonic()

    def check(self):
        if self.cancel is not None and self.cancel.is_set():
            raise Cancelled("TIDAL request cancelled")
        if self.remaining() <= 0:
            raise DeadlineExceeded("TIDAL didn't answer in time")


class _Pending:
    __slots__ = ("state", "verifier", "auth_url", "created_ns", "generation", "attempt", "client_id")

    def __init__(self, state, verifier, auth_url, created_ns, generation, attempt, client_id):
        self.state, self.verifier, self.auth_url = state, verifier, auth_url
        self.created_ns, self.generation, self.attempt, self.client_id = created_ns, generation, attempt, client_id

    def __repr__(self):  # never the verifier
        return "_Pending()"


class _Flight:
    """One refresh in flight for one session and access token; waiters share its outcome."""

    def __init__(self, generation, session, access):
        self.key = (generation, session, access)
        self.event = threading.Event()
        self.result = None
        self.error = None


# The only requests this client makes: (method, host, path). The manifest path gets a checked numeric id.
_ROUTES = {"token": ("POST", "auth.tidal.com", "/v1/oauth2/token"),
           "me": ("GET", "openapi.tidal.com", "/v2/users/me"),
           "manifest": ("GET", "openapi.tidal.com", "/v2/trackManifests/")}


class TidalDirect:
    """The server's one TIDAL direct client. `state_dir` is its own dedicated private directory."""

    def __init__(self, state_dir, *, http=None, clock=time.time_ns, monotonic=time.monotonic,
                 token=secrets.token_bytes):
        self.state_dir = os.fspath(state_dir)
        self._http = http
        self._hardened = False
        self._clock = clock
        self._monotonic = monotonic
        self._token = token
        self._lock = threading.Lock()
        self._config = None          # (client_id, error reason): read once per process
        self._loaded = False
        self._record = None
        self._broken = ""            # a store failure that leaves the in-memory session unusable
        self._generation = 0         # bumped by clear, a new session and a terminal refusal
        self._attempt = 0            # bumped by every new pending Connect, cancel and clear
        self._pending = None
        self._completing = None      # the consumed _Pending whose complete() is in flight (cancel_pending fences it)
        self._used = []              # digests of recently consumed callback states (replay)
        self._flight = None

    # ---- public API ----

    def status(self):
        """Public connection state. Never calls out, never creates or writes files."""
        with self._lock:
            client_id, error = self._client_id()
            if error:
                return self._status(None, error)
            try:
                record = self._current(client_id)
            except StoreError as e:
                return self._status(None, e.reason)
            return self._status(record)

    def connect(self, *, cancel=None, deadline_s=DEADLINE_S):
        """The owner chose Connect: the status, plus `auth_url` and `oauth_state` (the callback's CSRF state) while
        a PKCE authorization is pending. No network. A live pending one is handed back again instead of a new one."""
        op = _Op(cancel, deadline_s, self._monotonic)
        op.check()
        with self._lock:
            client_id = self._require_client_id()
            record = self._current(client_id)
            if record is not None and record.live():
                return self._status(record)
            now = self._clock()
            pending = self._live_pending(now)
            if pending is None:
                state = _b64url(self._token(32))
                verifier = _b64url(self._token(64))
                self._attempt += 1
                pending = self._pending = _Pending(state, verifier,
                                                   authorize_url(client_id, state, code_challenge(verifier)),
                                                   now, self._generation, self._attempt, client_id)
            logger.info("tidal_direct op=connect result=pending")
            return {**self._status(record), "auth_url": pending.auth_url, "oauth_state": pending.state}

    def complete(self, state, code, *, cancel=None, deadline_s=DEADLINE_S):
        """The callback came back with `state` and `code`. The state must be the live pending one; it is used up
        here, before any network call. Then: exchange the code (never retried), check the account, save."""
        op = _Op(cancel, deadline_s, self._monotonic)
        if not isinstance(state, str) or not STATE.match(state) or not isinstance(code, str) \
                or not _CODE.match(code):
            raise PendingStateError("That TIDAL callback is malformed", reason="malformed")
        with self._lock:
            client_id = self._require_client_id()
            digest = _digest(state)
            if digest in self._used:
                raise PendingStateError("That TIDAL callback was already used", reason="replay")
            pending = self._pending
            if pending is None:
                raise PendingStateError("No TIDAL authorization is pending: Connect again", reason="no_pending")
            if not hmac.compare_digest(pending.state.encode(), state.encode()):
                raise PendingStateError("That TIDAL callback isn't the pending one", reason="state_mismatch")
            self._pending = None
            self._used = (self._used + [digest])[-_USED_STATES:]
            if pending.generation != self._generation or pending.attempt != self._attempt \
                    or pending.client_id != client_id \
                    or self._clock() - pending.created_ns >= PENDING_TTL_S * 1_000_000_000:
                raise PendingStateError("That TIDAL authorization expired: Connect again", reason="expired")
            generation, attempt = self._generation, self._attempt
            self._completing = pending
        try:
            op.check()
            form = {"grant_type": "authorization_code", "client_id": client_id, "code": code,
                    "redirect_uri": CALLBACK, "code_verifier": pending.verifier}
            response = self._send("token", op, form=form)
            self._fence(generation, attempt)
            if response.status != 200:
                raise self._token_error(response, "TIDAL refused the authorization: Connect again")
            tokens = parse_token(response.body, need_refresh=True)
            account = self._account(tokens["access_token"], op)
            with self._lock:
                self._fence_locked(generation, attempt)
                op.check()
                record = _Record(client_id, secrets.token_hex(16), tokens["access_token"], tokens["refresh_token"],
                                 self._clock() + tokens["expires_in"] * 1_000_000_000, _digest(account))
                self._save(record)
                self._generation += 1  # a new session: work begun on any earlier one is stale
                logger.info("tidal_direct op=complete result=connected")
                return self._status(record)
        finally:
            with self._lock:
                if self._completing is pending:  # never a newer attempt's
                    self._completing = None

    def cancel_pending(self, state):
        """The owner abandoned the authorization whose callback carries `state`: drop it, or fence its complete()
        still in flight so nothing it gets back is saved. No network, no disk."""
        if not isinstance(state, str):
            raise PendingStateError("That TIDAL callback is malformed", reason="malformed")
        with self._lock:
            pending, completing = self._pending, self._completing
            cancelled = pending is not None and hmac.compare_digest(pending.state.encode(), state.encode())
            if cancelled:
                self._pending = None
                self._attempt += 1
            elif completing is not None and completing.generation == self._generation \
                    and completing.attempt == self._attempt \
                    and hmac.compare_digest(completing.state.encode(), state.encode()):
                cancelled = True
                self._completing = None
                self._attempt += 1  # its next fence raises Superseded
            logger.info("tidal_direct op=cancel result=%s", "cancelled" if cancelled else "no_match")
            client_id, error = self._client_id()
            record = None
            try:
                record = None if error else self._current(client_id)
            except StoreError as e:
                error = e.reason
            return {**self._status(record, error), "cancelled": cancelled}

    def clear(self):
        """Disconnect locally: forget the pending authorization and remove the dedicated token file. Every result
        still in flight is dropped when it lands. TIDAL's grant itself is not revoked by this."""
        with self._lock:
            self._generation += 1
            self._attempt += 1
            self._pending = None
            self._completing = None
            self._flight = None
            self._loaded, self._record = True, None
            try:
                _remove(self.state_dir, TOKEN_FILE)
                self._broken = ""
            except StoreError as e:
                self._broken = e.reason  # the file is still there: nothing may use it in this process
            logger.info("tidal_direct op=clear result=%s", self._broken or "cleared")
            return self._status(None, self._client_id()[1] or self._broken)

    def is_current(self, generation):
        """True while `generation` (a manifest's auth_generation) is the current linked session's: no
        Disconnect, newer session or terminal refusal since. No network, no disk."""
        with self._lock:
            return type(generation) is int and generation == self._generation and not self._broken \
                and self._record is not None and self._record.live()

    def manifest(self, track_id, quality, *, expected_s, cancel=None, deadline_s=DEADLINE_S):
        """The official DASH manifest of one track at LOSSLESS (FLAC) or HI_RES_LOSSLESS (FLAC_HIRES): parse_mpd's
        info plus quality, format, presentation, drm and `auth_generation` (check it with is_current before
        publishing anything made from it). `expected_s` is the song's catalog length."""
        if not tidal.is_track_id(track_id) or quality not in QUALITY_FORMATS:
            raise RequestRefused("Reef refused the TIDAL request", reason="argument")
        expected = _seconds(expected_s)
        if expected is None:
            raise RequestRefused("Reef refused the TIDAL request", reason="argument")
        op = _Op(cancel, deadline_s, self._monotonic)
        generation, record = self._session(op)
        # One refresh per operation in all: after an expiry refresh (ours or one adopted), a 401 is final.
        refreshed = record.expires_ns - self._clock() < REFRESH_MARGIN_S * 1_000_000_000
        if refreshed:
            record = self._refresh(generation, record, op)
        query = {"adaptive": "false", "formats": QUALITY_FORMATS[quality], "manifestType": "MPEG_DASH",
                 "uriScheme": "DATA", "usage": "PLAYBACK"}
        while True:
            response = self._send("manifest", op, track_id=track_id, query=query, bearer=record.access,
                                  limit=_MANIFEST_MAX)
            self._fence(generation)
            if response.status != 401:
                break
            if refreshed:
                self._refused_for_good(generation, record)
            record, refreshed = self._refresh(generation, record, op), True
        if response.status != 200:
            raise self._manifest_error(response)
        info = parse_manifest(response.body, track_id, quality, expected)
        self._fence(generation)
        op.check()
        logger.info("tidal_direct op=manifest track=%s result=ok", track_id)
        return {**info, "auth_generation": generation}

    # ---- state (self._lock held unless said otherwise) ----

    def _client_id(self):
        """(client_id, "") or ("", reason). Read once per process; a change needs a restart."""
        if self._config is None:
            try:
                raw = _read(self.state_dir, CONFIG_FILE)
                self._config = ("", "setup_required") if raw is None else (_parse_config(raw), "")
            except (StoreError, SetupRequired) as e:
                self._config = ("", e.reason)
        return self._config

    def _require_client_id(self):
        client_id, error = self._client_id()
        if error == "setup_required":
            raise SetupRequired("TIDAL isn't set up on this server", reason="setup_required")
        if error:
            raise SetupRequired("TIDAL's configuration is unusable", reason=error)
        return client_id

    def _current(self, client_id):
        """The token record for this configuration (None when there is none or it was made for another)."""
        if self._broken:
            raise StoreError("TIDAL's private file is unavailable", reason=self._broken)
        if not self._loaded:
            raw = _read(self.state_dir, TOKEN_FILE)
            try:
                self._record = None if raw is None else _Record.decode(raw)
            except ValueError:
                raise StoreError("TIDAL's private file is malformed", reason="store_record") from None
            self._loaded = True
        record = self._record
        return record if record is not None and record.bound_to(client_id) else None

    def _save(self, record):
        try:
            _write(self.state_dir, TOKEN_FILE, record.encode())
        except StoreError as e:
            self._broken = e.reason
            raise
        self._loaded, self._record = True, record

    def _live_pending(self, now):
        p = self._pending
        if p is not None and p.generation == self._generation and p.attempt == self._attempt \
                and now - p.created_ns < PENDING_TTL_S * 1_000_000_000:
            return p
        return None

    def _status(self, record, error=""):
        now = self._clock()
        pending = None if error else self._live_pending(now)
        if error:
            state = "unavailable"
        elif record is not None and record.live():
            state = "connected"
        elif pending is not None:
            state = "pending"
        elif record is not None and record.dead:
            state = "expired"
        else:
            state = "not_connected"
        result = {"provider": PROVIDER, "state": state, "connected": state == "connected",
                  "authorization": "linked" if state == "connected" else "none",
                  "playback": "unverified",  # a linked account is not proof of full audio
                  "expires_at": _iso(record.expires_ns) if state == "connected" else "",
                  "pending_expires_at": _iso(pending.created_ns + PENDING_TTL_S * 1_000_000_000)
                  if state == "pending" else ""}
        if error:
            result["error"] = error
        return result

    def _fence_locked(self, generation, attempt=None):
        if self._generation != generation or attempt is not None and self._attempt != attempt:
            logger.info("tidal_direct op=fence result=superseded")
            raise Superseded("TIDAL's connection changed during the request")

    def _fence(self, generation, attempt=None):
        with self._lock:
            self._fence_locked(generation, attempt)

    def _session(self, op):
        """(generation, live record) for an authenticated request, else a typed error."""
        op.check()
        with self._lock:
            record = self._current(self._require_client_id())
            if record is None:
                raise ConnectionRequired("TIDAL isn't connected: Connect first", reason="not_connected")
            if not record.live():
                raise ConnectionRequired("TIDAL's connection expired: Connect again", reason="expired")
            return self._generation, record

    def _refused_for_good(self, generation, record):
        """TIDAL refused this session for good: keep a tombstone (no secrets) so a restart can't revive it, and
        fence everything begun on it. Raises ConnectionRequired(expired), or Superseded when it's already stale."""
        with self._lock:
            self._fence_locked(generation)
            if self._record is None or self._record.session != record.session:
                raise Superseded("TIDAL's connection changed during the request")
            self._generation += 1
            try:
                self._save(record.tombstone())
            finally:
                logger.info("tidal_direct op=refresh result=expired")
        raise ConnectionRequired("TIDAL's connection expired: Connect again", reason="expired")

    def _refresh(self, generation, record, op):
        """A fresh access token for `record`'s session, single-flight; no lock held across the network. Another
        refresh that already landed is used instead. A rotated refresh token replaces the old only when valid;
        an absent one keeps the old. invalid_grant ends the session (tombstone)."""
        while True:
            with self._lock:
                self._fence_locked(generation)
                current = self._record
                if current is None or not current.live() or current.session != record.session:
                    raise Superseded("TIDAL's connection changed during the request")
                if current.access != record.access:
                    return current  # someone else refreshed meanwhile
                key = (generation, current.session, current.access)
                flight = self._flight if self._flight is not None and self._flight.key == key else None
                owner = flight is None
                if owner:
                    flight = self._flight = _Flight(*key)
            if not owner:
                while not flight.event.wait(min(0.05, max(op.remaining(), 0.001))):
                    op.check()
                op.check()
                if isinstance(flight.error, (Cancelled, DeadlineExceeded)):
                    continue  # its owner gave up; try again ourselves
                if flight.error is not None:
                    raise flight.error
                self._fence(generation)
                return flight.result
            try:
                flight.result = self._refresh_once(generation, current, op)
                return flight.result
            except TidalDirectError as e:
                flight.error = e
                raise
            except Exception:
                flight.error = ProtocolError("TIDAL's token refresh failed", reason="refresh")
                raise flight.error from None
            finally:
                flight.event.set()
                with self._lock:
                    if self._flight is flight:
                        self._flight = None

    def _refresh_once(self, generation, record, op):
        form = {"grant_type": "refresh_token", "refresh_token": record.refresh, "client_id": record.client_id,
                "scope": " ".join(SCOPES)}
        response = self._send("token", op, form=form)
        self._fence(generation)
        if response.status in (400, 401) and _grant_error(response.body) in _TERMINAL_GRANT_ERRORS:
            self._refused_for_good(generation, record)
        if response.status != 200:
            raise self._token_error(response, "TIDAL refused to refresh the connection")
        tokens = parse_token(response.body, need_refresh=False)
        with self._lock:
            self._fence_locked(generation)
            op.check()
            current = self._record
            if current is None or current.session != record.session or current.access != record.access:
                raise Superseded("TIDAL's connection changed during the request")
            fresh = _Record(record.client_id, record.session, tokens["access_token"],
                            tokens["refresh_token"] or record.refresh,
                            self._clock() + tokens["expires_in"] * 1_000_000_000, record.account)
            self._save(fresh)  # same account and session: no new generation
            logger.info("tidal_direct op=refresh result=ok")
            return fresh

    def _account(self, access, op):
        response = self._send("me", op, bearer=access)
        if response.status in (401, 403):
            raise AuthRefused("TIDAL refused the account check: Connect again", reason="account",
                              status=response.status)
        if response.status != 200:
            raise self._status_error(response, "TIDAL's account check failed")
        return parse_account(response.body)

    # ---- errors ----

    def _status_error(self, response, message):
        status = response.status
        if status == 429:
            return Unavailable("TIDAL is rate limiting Reef", reason="rate_limited", status=status,
                               retry_after=response.retry_after)
        if 500 <= status < 600:
            return Unavailable("TIDAL is unavailable right now", reason=f"http_{status}", status=status,
                               retry_after=response.retry_after)
        return ProtocolError(message, reason=f"http_{status}", status=status)

    def _token_error(self, response, message):
        if response.status in (400, 401) and _grant_error(response.body):
            return AuthRefused(message, reason=_grant_error(response.body), status=response.status)
        return self._status_error(response, message)

    def _manifest_error(self, response):
        code = _api_error(response.body)
        if response.status == 403 and code in _MANIFEST_403:
            return StreamRefused("TIDAL won't play this track for this account", reason=code.lower(), status=403)
        if response.status == 403:
            return StreamRefused("TIDAL won't play this track for this account", reason="not_entitled",
                                 status=403)
        if response.status == 404:
            return StreamRefused("TIDAL doesn't have this track", reason="not_found", status=404)
        return self._status_error(response, "TIDAL's manifest request failed")

    # ---- HTTP ----

    def _client(self):
        with self._lock:
            if self._http is None:
                self._http = requests.Session()
            if not self._hardened:  # also an injected session: it gets exactly these settings
                session = self._http
                session.trust_env = False  # no proxies, CA bundles or netrc from the environment
                session.proxies.clear()
                session.auth = None
                session.headers.clear()
                session.max_redirects = 0
                session.cookies.set_policy(DefaultCookiePolicy(allowed_domains=[]))  # no cookies, ever
                session.cookies.clear()
                self._hardened = True
            return self._http

    def _send(self, route, op, *, track_id="", query=None, form=None, bearer="", limit=_JSON_MAX):
        """One request on a fixed route. Redirects (any host) are refused, bodies bounded, responses closed."""
        method, host, path = _ROUTES[route]
        if route == "manifest":
            if not tidal.is_track_id(track_id):
                raise RequestRefused("Reef refused the TIDAL request", reason="route")
            path += track_id
        url = f"https://{host}{path}"
        if query:
            url += "?" + urlencode(query, quote_via=quote, safe="")
        parts = urlsplit(url)
        if parts.scheme != "https" or parts.hostname != host or parts.port is not None or parts.path != path:
            raise RequestRefused("Reef refused the TIDAL request", reason="route")
        headers = {"Accept": "application/json" if host == "auth.tidal.com" else "application/vnd.api+json",
                   "Accept-Encoding": "identity", "User-Agent": "Reef"}
        data = None
        if form is not None:
            if host != "auth.tidal.com" or bearer:
                raise RequestRefused("Reef refused the TIDAL request", reason="route")
            headers["Content-Type"] = "application/x-www-form-urlencoded"
            data = urlencode(form, quote_via=quote, safe="").encode("ascii")
        if bearer:
            if host != "openapi.tidal.com":
                raise RequestRefused("Reef refused the TIDAL request", reason="route")
            headers["Authorization"] = f"Bearer {bearer}"
        op.check()
        remaining = op.remaining()
        try:
            response = self._client().request(
                method, url, headers=headers, data=data, allow_redirects=False, stream=True, proxies={},
                hooks={"response": [_refuse_redirect]},
                timeout=(max(min(_CONNECT_TIMEOUT, remaining), 0.01), max(min(_READ_TIMEOUT, remaining), 0.01)))
        except _Redirect as e:
            logger.info("tidal_direct op=%s result=redirect", route)
            raise RequestRefused("TIDAL's redirect was refused", reason="redirect", status=e.status) from None
        except requests.Timeout:
            logger.info("tidal_direct op=%s result=timeout", route)
            raise DeadlineExceeded("TIDAL didn't answer in time") from None
        except requests.RequestException:
            logger.info("tidal_direct op=%s result=network", route)
            raise Unavailable("TIDAL is unreachable", reason="network") from None
        try:
            status = int(response.status_code)
            if 300 <= status < 400:
                logger.info("tidal_direct op=%s result=redirect", route)
                raise RequestRefused("TIDAL's redirect was refused", reason="redirect", status=status)
            length = (response.headers.get("Content-Length") or "").strip()
            if length.isdigit() and int(length) > limit:
                raise RequestRefused("TIDAL's answer is too large", reason="size", status=status)
            chunks, size = [], 0
            try:
                for chunk in response.iter_content(65536):
                    op.check()
                    size += len(chunk)
                    if size > limit:
                        raise RequestRefused("TIDAL's answer is too large", reason="size", status=status)
                    chunks.append(chunk)
                op.check()
            except requests.Timeout:
                raise DeadlineExceeded("TIDAL's answer timed out") from None
            except requests.RequestException:
                raise Unavailable("TIDAL's answer was cut off", reason="network") from None
            logger.info("tidal_direct op=%s status=%d", route, status)
            return _Response(status, _retry_after(response.headers.get("Retry-After")), b"".join(chunks))
        finally:
            response.close()


class _Redirect(Exception):
    def __init__(self, status):
        super().__init__("redirect")
        self.status = status


def _refuse_redirect(response, **_):
    """A response hook: requests runs it before its own redirect handling, which would read a 3xx body whole
    (even with allow_redirects=False). Any 3xx, same host or not, is closed unread and refused here."""
    if 300 <= response.status_code < 400:
        response.close()
        raise _Redirect(int(response.status_code))
    return response


class _Response:
    __slots__ = ("status", "retry_after", "body")

    def __init__(self, status, retry_after, body):
        self.status, self.retry_after, self.body = status, retry_after, body
