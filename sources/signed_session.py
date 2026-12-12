"""Signed gateway sessions for the Amazon Music, Deezer, Qobuz and Tidal sources (server side only).

Those four Mornye/SpotiFLAC extensions fetch audio through one HTTPS gateway (api.zarz.moe/v2) that answers only
HMAC-signed requests made with a per-install session. The owner gets that session by opening the gateway's
verification page once (Connect) and coming back through a callback carrying a one-time grant, which this host
exchanges for the session. This module is a narrow Python port of that host protocol from the Mornye app
(github.com/mornyeapp/Mornye, MIT, commit 1d7f60f5: `rust_backend/crates/extensions/src/signed_session/`;
provenance in docs/sources/provenance/mornye-signed-session/, behaviour in docs/sources/signed_session.md).
It is not a plugin runtime: nothing here loads or runs extension code.

The adapter-facing API is `SignedSessionHost`: status / connect / complete / clear / signed_json, one isolated
scope per provider ("am", "dz", "qb", "td"; namespace + base URL + app version + platform, as each manifest pins
them). Nothing touches the disk or the network on import or construction; only connect() bootstraps, so reading
a track never opens a browser or asks the gateway for a challenge: a missing session raises ConnectionRequired
and the UI offers Connect. Session secrets stay in a 0600 file under a 0700 directory and never appear in a
return value, an exception or a log line.

Retired in production: `default_host()` returns Reef's own service (sources/provider_connections.py), never a
SignedSessionHost, so no runtime path or flag reaches the gateway. The host stays only as an offline reference for
that protocol and its tests.
"""
import base64
import calendar
import hashlib
import hmac
import json
import logging
import os
import re
import secrets
import stat
import threading
import time
from dataclasses import dataclass, field
from email.utils import parsedate_to_datetime
from http.cookiejar import DefaultCookiePolicy
from pathlib import Path
from urllib.parse import parse_qsl, quote, quote_plus, urlencode, urlsplit, urlunsplit

import requests

logger = logging.getLogger(__name__)

CALLBACK_URL = "reef://session-grant"  # Reef's own scheme; Mornye's default is mornye://session-grant
PENDING_TTL_S = 600  # how long a challenge's state accepts its callback
CHALLENGE_REUSE_S = 180  # connect() hands back the same challenge this long (protocol coordinator: 180 s)
REFRESH_AHEAD_S = 3600  # refresh a session that expires within the hour (protocol Record::refresh_due)
DEADLINE_S = 30  # default bound for one operation, waits and retries included (complete_grant: 30 s)
_CONNECT_TIMEOUT = 5
_READ_TIMEOUT = 15
_RESPONSE_MAX = 2 * 1024 * 1024
_RECORD_MAX = 64 * 1024
_BODY_MAX = 64 * 1024
_FIELD_MAX = 4096
_PROVIDER_RETRIES = 2  # 503 PROVIDER_UNAVAILABLE same_operation (fetch.rs)
_PROVIDER_DELAY_MAX = 120
_EXCHANGE_ATTEMPTS = 3  # 429 on exchange is retried twice (exchange.rs)
_RECORD_FIELDS = ("install_id", "session_id", "session_secret", "expires_at",
                  "namespace", "base_url", "app_version", "platform")
_RESPONSE_FIELDS = ("session_id", "session_secret", "expires_at", "challenge_id", "challenge_url", "auth_url")
# Only these characters in a signed path, so the path the gateway escapes is the path as written (the escaping
# helper lives in Mornye's network crate, outside the pinned files; every real route below is plain ASCII).
_PATH = re.compile(r"/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*\Z")
_TOKEN = re.compile(r"[A-Za-z0-9._~-]{8,256}\Z")  # callback state and challenge ids
_TICKET = re.compile(r"[A-Za-z0-9._~:+/=-]{1,512}\Z")
_QUERY_KEY = re.compile(r"[A-Za-z0-9_]{1,64}\Z")
_DIGITS = re.compile(r"[0-9]+\Z")


@dataclass(frozen=True)
class ScopeConfig:
    """One provider's signedSession block, exactly as its pinned manifest declares it."""
    provider: str
    extension: str
    app_version: str
    routes: tuple  # (method, path regex) pairs signed_json() accepts
    namespace: str = "zarz-v2"
    base_url: str = "https://api.zarz.moe/v2"
    platform: str = "extension"
    scheme_label: str = "ZARZ-HMAC-V1"
    header_prefix: str = "X-Zarz-"
    time_window: int = 300
    bootstrap: str = "/bootstrap"
    challenge: str = "/challenge"
    exchange: str = "/session/exchange"
    refresh: str = "/session/refresh"

    def allows(self, method, path):
        return any(m == method and re.fullmatch(p, path) for m, p in self.routes)


_TICKETS = ("POST", r"/tickets")
# Routes are the gateway paths each extension's index.js signs (registry archives, sha256-checked).
SCOPES = {
    "am": ScopeConfig("am", "amazon", "amzn@2.3.12", (_TICKETS, ("POST", r"/dl/amazeamazeamaze"))),
    "dz": ScopeConfig("dz", "deezer", "deezer@1.3.5", (_TICKETS, ("POST", r"/dl/dzr"))),
    "qb": ScopeConfig("qb", "qobuz-web", "qobuz-web@1.2.21", (
        _TICKETS, ("POST", r"/dl/qbz"),
        ("GET", r"/qbz/(?:track|album|playlist|artist)/get"), ("GET", r"/qbz/artist/page"),
        ("GET", r"/qbz/(?:track|album|artist)/search"))),
    "td": ScopeConfig("td", "tidal-web", "tidal-web@1.2.5", (_TICKETS, ("POST", r"/dl/tid"))),
}


# ---- errors: every message is built from fixed text and public fields, never from a secret or a raw body ----

class SignedSessionError(Exception):
    code = "signed_session_error"

    def __init__(self, provider, message, reason=""):
        super().__init__(f"{provider}: {message}")
        self.provider = provider
        self.reason = reason

    def to_dict(self):
        return {"error": self.code, "provider": self.provider, "reason": self.reason, "message": str(self)}


class UnknownProvider(SignedSessionError):
    code = "unknown_provider"


class ConnectionRequired(SignedSessionError):
    """No usable session for this provider: the owner has to Connect (reason: not_connected, expired, invalid)."""
    code = "connection_required"


class VerificationRequired(ConnectionRequired):
    """The gateway asked for verification of this session (428 VERIFY_REQUIRED): Connect again."""
    code = "verification_required"


class PendingStateError(SignedSessionError):
    """A callback refused before any network call (reason: no_pending, state_mismatch, expired, replay)."""
    code = "pending_state"


class RequestRefused(SignedSessionError):
    """Reef refused to send or accept something (reason: route, header, body, query, redirect, off_host, size)."""
    code = "request_refused"


class GatewayError(SignedSessionError):
    """The gateway answered with an error status. Only its typed contract fields are kept."""
    code = "gateway_error"

    def __init__(self, provider, message, status=0, contract=None, retry_after=0):
        contract = contract or ErrorContract()
        super().__init__(provider, f"{message}: HTTP {status}" + (f" {contract.code}" if contract.code else ""),
                         reason=contract.code.lower())
        self.status = status
        self.gateway_code = contract.code
        self.origin = contract.origin
        self.action = contract.action
        self.retryable = contract.retryable
        self.retry_mode = contract.retry_mode
        self.retry_after = retry_after

    def to_dict(self):
        return {**super().to_dict(), "status": self.status, "code": self.gateway_code, "origin": self.origin,
                "action": self.action, "retryable": self.retryable, "retry_mode": self.retry_mode,
                "retry_after": self.retry_after}


class ProviderUnavailable(GatewayError):
    """503 PROVIDER_UNAVAILABLE same_operation, still failing after the bounded retries."""
    code = "provider_unavailable"


class ProtocolError(SignedSessionError):
    code = "protocol_error"


class NetworkError(SignedSessionError):
    code = "network_error"


class Cancelled(SignedSessionError):
    code = "cancelled"


class DeadlineExceeded(SignedSessionError):
    code = "deadline_exceeded"


class Superseded(SignedSessionError):
    """clear() ran while this operation was in flight; its result was dropped."""
    code = "superseded"


class StoreError(SignedSessionError):
    code = "store_error"


# ---- protocol helpers (protocol.rs) ----

def parse_time(value):
    """RFC 3339 instant -> Unix nanoseconds, or None. A port of protocol.rs parse_time (Go's fallback parser:
    one- or two-digit hours, '.' or ',' fractions truncated to nanoseconds, offsets up to +24:60)."""
    if not isinstance(value, str):
        return None

    def number(text, minimum, maximum):
        return int(text) if minimum <= len(text) <= maximum and _DIGITS.match(text) else None

    date, sep, clock = value.strip().partition("T")
    if not sep:
        return None
    parts = date.split("-")
    if len(parts) != 3:
        return None
    year, month, day = number(parts[0], 4, 4), number(parts[1], 2, 2), number(parts[2], 2, 2)
    zone_at = next((i for i, ch in enumerate(clock) if ch in "Z+-"), None)
    if None in (year, month, day, zone_at):
        return None
    clock, zone = clock[:zone_at], clock[zone_at:]
    if zone == "Z":
        offset = 0
    else:
        sign, rest = zone[0], zone[1:]
        hours, sep, minutes = rest.partition(":")
        hours, minutes = number(hours, 2, 2), number(minutes, 2, 2)
        if not sep or hours is None or minutes is None or hours > 24 or minutes > 60 or sign not in "+-":
            return None
        offset = (hours * 3600 + minutes * 60) * (-1 if sign == "-" else 1)
    pieces = clock.split(":")
    if len(pieces) != 3:
        return None
    hours, minutes = number(pieces[0], 1, 2), number(pieces[1], 2, 2)
    cut = min((i for i in (pieces[2].find("."), pieces[2].find(",")) if i >= 0), default=-1)
    seconds, fraction = (pieces[2][:cut], pieces[2][cut + 1:]) if cut >= 0 else (pieces[2], "")
    seconds = number(seconds, 2, 2)
    if fraction:
        if not _DIGITS.match(fraction):
            return None
        digits = fraction[:9]
        nanos = int(digits) * 10 ** (9 - len(digits))
    elif "." in value or "," in value:
        return None
    else:
        nanos = 0
    if None in (hours, minutes, seconds) or not (1 <= month <= 12) or hours > 23 or minutes > 59 or seconds > 59:
        return None
    try:
        days = calendar.monthrange(year, month)[1]
    except ValueError:
        return None
    if not 1 <= day <= days:
        return None
    unix = calendar.timegm((year, month, day, hours, minutes, seconds))
    return (unix - offset) * 1_000_000_000 + nanos


def _reject_constant(name):
    raise ValueError(f"invalid JSON constant {name}")


class _Pairs(list):
    pass


_ASCII_LOWER = str.maketrans("ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz")


def _loads(raw, **kwargs):
    """Strict JSON from bytes: UTF-8 only (no BOM, no UTF-16 guessing), no NaN/Infinity."""
    text = raw.decode("utf-8") if isinstance(raw, (bytes, bytearray)) else raw
    return json.loads(text, parse_constant=_reject_constant, **kwargs)


def object_fields(raw, strings=(), booleans=(), integers=()):
    """Typed fields of a JSON object, as protocol.rs object_fields decodes them (Go's decoder): ASCII
    case-insensitive keys, null leaves a field unset, a wrong type is an error, unknown keys are ignored."""
    value = _loads(raw, object_pairs_hook=_Pairs)
    if value is None:
        return {}
    if not isinstance(value, _Pairs):
        raise ValueError("not a JSON object")
    result = {}
    for key, item in value:
        key = key.translate(_ASCII_LOWER)
        kind = 0 if key in strings else 1 if key in booleans else 2 if key in integers else None
        if kind is None or item is None:
            continue
        valid = (isinstance(item, str) if kind == 0 else isinstance(item, bool) if kind == 1
                 else type(item) is int and -(2 ** 63) <= item < 2 ** 63)
        if not valid:
            raise ValueError(f"invalid signed session field: {key}")
        result[key] = item
    return result


@dataclass(frozen=True)
class ErrorContract:
    """The gateway's typed error answer (protocol.rs ErrorContract)."""
    code: str = ""
    origin: str = ""
    action: str = ""
    retryable: bool = False
    retry_mode: str = ""
    retry_after_seconds: int = 0

    @classmethod
    def parse(cls, body):
        try:
            f = object_fields(body, ("error", "code", "origin", "action", "retry_mode"), ("retryable",),
                              ("retry_after_seconds",))
        except (ValueError, UnicodeDecodeError, RecursionError):
            return cls()
        return cls(code=f.get("code", "").strip().upper()[:64], origin=f.get("origin", "").strip().lower()[:64],
                   action=f.get("action", "").strip().lower()[:64], retryable=f.get("retryable", False),
                   retry_mode=f.get("retry_mode", "").strip().lower()[:64],
                   retry_after_seconds=max(f.get("retry_after_seconds", 0), 0))

    def gateway_action(self, status):
        if (status, self.origin, self.code, self.action) == (401, "gateway", "SESSION_INVALID", "bootstrap_session"):
            return "bootstrap_session"
        if (status, self.origin, self.code, self.action) == (428, "gateway", "VERIFY_REQUIRED", "verify"):
            return "verify"
        return ""

    def provider_retry(self, status):
        return (status == 503 and self.origin == "provider" and self.code == "PROVIDER_UNAVAILABLE"
                and self.retryable and self.retry_mode == "same_operation")

    def request_auth_invalid(self, status):
        return status == 403 and self.origin == "gateway" and self.code == "REQUEST_AUTH_INVALID" and not self.action


def _http_date(value, now_ns):
    try:
        when = parsedate_to_datetime(value)
    except (TypeError, ValueError, IndexError):
        return None
    if when is None or when.tzinfo is None:
        return None
    return int(when.timestamp() * 1_000_000_000) - now_ns


def retry_after(value, now_ns):
    """Whole seconds from a Retry-After header (protocol.rs retry_after); 0 when absent or unreadable."""
    value = (value or "").strip()
    if re.fullmatch(r"[+-]?[0-9]{1,18}", value):
        return max(int(value), 0)
    nanos = _http_date(value, now_ns) if value else None
    return max(nanos // 1_000_000_000, 0) if nanos is not None else 0


def provider_delay(header, contract, now_ns):
    """Seconds to wait before retrying a 503 same_operation (protocol.rs provider_delay): Retry-After first,
    then the contract's retry_after_seconds, then 1 s; never more than 120 s."""
    if header is not None:
        nanos = (int(header) * 1_000_000_000 if re.fullmatch(r"[+-]?[0-9]{1,18}", header)
                 else _http_date(header, now_ns))
        if nanos and nanos > 0:
            return min(nanos, _PROVIDER_DELAY_MAX * 1_000_000_000) / 1e9
    if contract.retry_after_seconds > 0:
        return float(min(contract.retry_after_seconds, _PROVIDER_DELAY_MAX))
    return 1.0


def _b64url(digest):
    return base64.urlsafe_b64encode(digest).rstrip(b"=").decode()


def scope_filename(config):
    """protocol.rs filename(): "<namespace>-<first 16 hex of sha256(namespace, base URL, app version,
    platform)>.json", so the four providers sharing one gateway namespace still get four files."""
    scope = "\n".join((config.namespace, config.base_url.strip().lower(), config.app_version.strip().lower(),
                       config.platform.strip().lower()))
    return f"{config.namespace}-{hashlib.sha256(scope.encode()).hexdigest()[:16]}.json"


def signed_headers(config, session_id, session_secret, method, url, body, now_ns, nonce):
    """The request headers protocol.rs signed_headers() produces.

    rolling   = base64url(HMAC-SHA256(key=secret, "<unix seconds // window>:<session id>"))
    signature = base64url(HMAC-SHA256(key=rolling, "\\n".join(scheme, METHOD, escaped path, "", sha256(body) hex,
                timestamp, nonce, session id, app version, platform)))
    The query line is empty on purpose, even when the URL has a query; the key of the second HMAC is the rolling
    value's base64url text. base64url drops its padding.
    """
    path = urlsplit(url).path
    if not _PATH.match(path):
        raise ValueError("signed path has characters outside the allowed set")
    seconds, nanos = divmod(now_ns, 1_000_000_000)
    timestamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(seconds)) + f".{nanos // 1_000_000:03d}Z"
    if config.time_window <= 0:
        raise ValueError("invalid signed session time window")
    window = seconds // config.time_window
    rolling = _b64url(hmac.new(session_secret.encode(), f"{window}:{session_id}".encode(), hashlib.sha256).digest())
    body_hash = hashlib.sha256(body).hexdigest()
    signing = "\n".join((config.scheme_label, method, path, "", body_hash, timestamp, nonce, session_id,
                         config.app_version, config.platform))
    signature = _b64url(hmac.new(rolling.encode(), signing.encode(), hashlib.sha256).digest())
    p = config.header_prefix
    return {f"{p}Session": session_id, f"{p}Timestamp": timestamp, f"{p}Nonce": nonce,
            f"{p}Body-SHA256": body_hash, f"{p}Signature": signature, f"{p}App-Version": config.app_version,
            f"{p}Platform": config.platform}


def with_query(url, values):
    """Set query parameters the way protocol.rs with_query does (Go url.Values: keys sorted, QueryEscape)."""
    parts = urlsplit(url)
    query = {}
    for key, value in parse_qsl(parts.query, keep_blank_values=True):
        query.setdefault(key, []).append(value)
    for key, value in values:
        query[key] = [value]
    encoded = "&".join(f"{quote_plus(k)}={quote_plus(v)}" for k in sorted(query) for v in query[k])
    return urlunsplit((parts.scheme, parts.netloc, parts.path, encoded, parts.fragment))


def callback_url(state):
    return with_query(CALLBACK_URL, (("cb_version", "v2grant"), ("state", state)))


# ---- stored record ----

@dataclass
class _Record:
    install_id: str = ""
    session_id: str = ""
    session_secret: str = ""
    expires_at: str = ""
    namespace: str = ""
    base_url: str = ""
    app_version: str = ""
    platform: str = ""

    def __repr__(self):  # never the secret
        return f"_Record(session={'yes' if self.session_id else 'no'}, expires_at={self.expires_at!r})"

    def has_session(self):
        return bool(self.session_id.strip() and self.session_secret.strip())

    def expires_ns(self):
        return parse_time(self.expires_at)

    def usable(self, now_ns):
        # Stricter than Record::usable: an expiry that is missing or unreadable is not a session.
        expires = self.expires_ns()
        return self.has_session() and expires is not None and now_ns < expires

    def same_session(self, other):
        return bool(self.session_id) and self.session_id == other.session_id \
            and hmac.compare_digest(self.session_secret, other.session_secret)

    def generation(self):
        if not self.session_id or not self.session_secret:
            return ""
        return hashlib.sha256(f"{self.session_id}\n{self.session_secret}".encode()).hexdigest()

    def clear(self):
        self.session_id = self.session_secret = self.expires_at = ""

    def matches(self, config):
        return (self.namespace, self.base_url, self.app_version, self.platform) == \
            (config.namespace, config.base_url, config.app_version, config.platform)

    def normalize_scope(self, config):
        """protocol.rs normalize_scope: a record written for another scope keeps its install id, not its session."""
        if self.matches(config):
            return False
        if self.namespace or self.base_url or self.app_version or self.platform:
            self.clear()
        self.namespace, self.base_url = config.namespace, config.base_url
        self.app_version, self.platform = config.app_version, config.platform
        return True

    def refresh_due(self, config, now_ns):
        expires = self.expires_ns()
        return bool(config.refresh) and self.usable(now_ns) and expires - now_ns <= REFRESH_AHEAD_S * 1_000_000_000

    def encode(self):
        return json.dumps({k: getattr(self, k) for k in _RECORD_FIELDS if k == "install_id" or getattr(self, k)},
                          indent=2).encode()

    @classmethod
    def decode(cls, raw):
        fields = object_fields(raw, _RECORD_FIELDS)
        if any(len(v) > _FIELD_MAX for v in fields.values()):
            raise ValueError("signed session field too long")
        return cls(**fields)


@dataclass
class _Pending:
    state: str
    auth_url: str
    created_ns: int
    generation: int

    def __repr__(self):
        return f"_Pending(created_ns={self.created_ns}, generation={self.generation})"


@dataclass
class _Scope:
    """One provider's in-memory coordination state (coordinator.rs State)."""
    config: ScopeConfig
    lock: threading.Lock = field(default_factory=threading.Lock)
    cond: threading.Condition = None
    clear_generation: int = 0
    completed_grant: str = ""  # sha256 of the last grant exchanged
    blocked_generation: str = ""  # generation() of a session the gateway asked to verify
    pending: _Pending = None
    bootstrap: "_Flight" = None  # the bootstrap in flight, shared by concurrent connect() calls
    refresh: "_Flight" = None
    exchanging: bool = False  # exchanges of different grants run one after another

    def __post_init__(self):
        self.cond = threading.Condition(self.lock)

    def blocked(self, record):
        generation = record.generation()
        return bool(generation) and self.blocked_generation == generation


class _Flight:
    """One shared HTTP operation (coordinator.rs Flight): waiters see its outcome instead of repeating it."""

    def __init__(self):
        self.done = False
        self.error = None

    def wait(self, scope, op):
        """Block (scope.lock held) until the flight lands; raise its error, unless that error was the owner's own
        cancel or deadline (then the waiter simply tries again)."""
        while not self.done:
            op.wait(scope.cond)
        if self.error is not None and not isinstance(self.error, (Cancelled, DeadlineExceeded)):
            raise self.error


class _Op:
    """One bounded operation: a deadline and an optional cancel event, checked between steps."""

    def __init__(self, provider, cancel, deadline_s, monotonic):
        self.provider = provider
        self.cancel = cancel
        self.monotonic = monotonic
        self.end = monotonic() + max(0.0, min(float(deadline_s), 300.0))

    def remaining(self):
        return self.end - self.monotonic()

    def check(self):
        if self.cancel is not None and self.cancel.is_set():
            raise Cancelled(self.provider, "operation cancelled")
        if self.remaining() <= 0:
            raise DeadlineExceeded(self.provider, "operation deadline exceeded")

    def wait(self, cond):
        """Wait on a scope condition (its lock held) for a little while, then recheck."""
        self.check()
        cond.wait(min(0.05, max(self.remaining(), 0.001)))
        self.check()


@dataclass
class _Response:
    status: int
    retry_after: str
    body: bytes


class SignedSessionHost:
    """Signed-session host for the providers in SCOPES. `state_dir` holds one record file per scope; it is created
    (0700) by the first operation that has to write, never on construction."""

    def __init__(self, state_dir, *, http=None, clock=time.time_ns, monotonic=time.monotonic, sleep=None,
                 token=secrets.token_hex):
        self.state_dir = Path(state_dir)
        self._http = http
        self._http_lock = threading.Lock()
        self._clock = clock
        self._monotonic = monotonic
        self._sleep = sleep
        self._token = token
        self._scopes = {key: _Scope(config) for key, config in SCOPES.items()}

    # ---- public API ----

    def status(self, provider):
        """Public connection state. Reads the record file if there is one; never writes, never calls out."""
        scope = self._scope(provider)
        with scope.lock:
            try:
                record = self._load(scope)
            except StoreError as e:
                return self._status(scope, None, error=e.reason)
            return self._status(scope, record)

    def connect(self, provider, *, cancel=None, deadline_s=DEADLINE_S):
        """The owner clicked Connect: return the session state, or the gateway verification URL to open.

        Single-flight per scope; a challenge younger than CHALLENGE_REUSE_S is handed back instead of a new one."""
        scope = self._scope(provider)
        op = _Op(provider, cancel, deadline_s, self._monotonic)
        while True:
            op.check()
            with scope.lock:
                record = self._load_for_write(scope)
                now = self._clock()
                if record.usable(now) and not scope.blocked(record):
                    scope.pending = None
                    return self._status(scope, record)
                pending = scope.pending
                if pending and pending.generation == scope.clear_generation \
                        and now - pending.created_ns < CHALLENGE_REUSE_S * 1_000_000_000:
                    return {**self._status(scope, record), "auth_url": pending.auth_url}
                if scope.bootstrap is not None:
                    scope.bootstrap.wait(scope, op)
                    continue
                flight = scope.bootstrap = _Flight()
                generation = scope.clear_generation
            try:
                outcome = self._bootstrap(scope, record, op, generation)
                with scope.lock:
                    return self._bootstrapped(scope, record, outcome, generation, op)
            except Exception as e:
                flight.error = e if isinstance(e, SignedSessionError) else ProtocolError(provider, "bootstrap failed")
                raise
            finally:
                with scope.lock:
                    scope.bootstrap = None
                    flight.done = True
                    scope.cond.notify_all()

    def _bootstrapped(self, scope, record, outcome, generation, op):
        """Apply a bootstrap answer (scope.lock held): a clear, cancel or deadline meanwhile drops it, a newer
        session wins over it."""
        provider = scope.config.provider
        self._fence(scope, generation, "bootstrap")
        op.check()
        latest = self._load_for_write(scope)
        now = self._clock()
        if latest.usable(now) and not latest.same_session(record) and not scope.blocked(latest):
            scope.pending = None
            return self._status(scope, latest)
        if isinstance(outcome, _Record):
            latest.session_id, latest.session_secret = outcome.session_id, outcome.session_secret
            latest.expires_at = outcome.expires_at
            self._save(scope, latest)
            scope.blocked_generation = ""
            scope.pending = None
            logger.info("signed_session op=connect provider=%s result=session", provider)
            return self._status(scope, latest)
        state, auth_url = outcome
        scope.pending = _Pending(state, auth_url, now, generation)
        logger.info("signed_session op=connect provider=%s result=challenge", provider)
        return {**self._status(scope, latest), "auth_url": auth_url}

    def complete(self, provider, state, grant, *, cancel=None, deadline_s=DEADLINE_S):
        """The verification callback came back with `state` and `grant`: exchange the grant for a session.

        The state must be this scope's live pending challenge (same generation, not expired); it is used up here,
        before any network call. Exchanges of one scope run one at a time."""
        scope = self._scope(provider)
        op = _Op(provider, cancel, deadline_s, self._monotonic)
        if not isinstance(state, str) or not isinstance(grant, str) or not grant.strip() \
                or len(grant) > _FIELD_MAX or any(ord(ch) < 0x21 or ord(ch) == 0x7F for ch in grant.strip()):
            raise PendingStateError(provider, "malformed callback", reason="malformed")
        grant = grant.strip()
        digest = hashlib.sha256(grant.encode()).hexdigest()
        with scope.lock:
            pending = scope.pending
            if pending is None:
                raise PendingStateError(provider, "no verification is pending", reason="no_pending")
            if not hmac.compare_digest(pending.state.encode(), state.encode()):
                raise PendingStateError(provider, "callback state does not match", reason="state_mismatch")
            if pending.generation != scope.clear_generation \
                    or self._clock() - pending.created_ns >= PENDING_TTL_S * 1_000_000_000:
                scope.pending = None
                raise PendingStateError(provider, "verification expired, Connect again", reason="expired")
            if hmac.compare_digest(digest, scope.completed_grant):
                raise PendingStateError(provider, "grant was already used", reason="replay")
            scope.pending = None
            generation = scope.clear_generation
            while scope.exchanging:
                op.wait(scope.cond)
            scope.exchanging = True
        try:
            return self._exchange(scope, grant, digest, generation, op)
        finally:
            with scope.lock:
                scope.exchanging = False
                scope.cond.notify_all()

    def clear(self, provider):
        """Forget this provider's session and any pending challenge. In-flight results are dropped when they land."""
        scope = self._scope(provider)
        with scope.lock:
            scope.clear_generation += 1
            scope.completed_grant = scope.blocked_generation = ""
            scope.pending = None
            scope.cond.notify_all()
            record = self._load(scope)
            if record is not None and (record.session_id or record.session_secret or record.expires_at):
                record.clear()
                self._save(scope, record)
            logger.info("signed_session op=clear provider=%s", provider)
            return self._status(scope, record)

    def cancel_pending(self, provider, state):
        """The owner cancelled the verification whose callback carries `state`: forget that challenge only.

        Matches the live pending challenge of the current clear generation, nothing else: a stale state, one a
        callback already used, or a newer Connect's challenge is left alone. Unlike clear() it keeps the stored
        session and the clear generation, so signed requests in flight on a connected session go on. Returns the
        status with `cancelled` saying whether a challenge was dropped. No network, no disk write."""
        scope = self._scope(provider)
        if not isinstance(state, str):
            raise PendingStateError(provider, "malformed cancel", reason="malformed")
        with scope.lock:
            pending = scope.pending
            cancelled = pending is not None and pending.generation == scope.clear_generation \
                and hmac.compare_digest(pending.state.encode(), state.encode())
            if cancelled:
                scope.pending = None
                scope.cond.notify_all()
            logger.info("signed_session op=cancel provider=%s result=%s", provider,
                        "cancelled" if cancelled else "no_match")
            try:
                record = self._load(scope)
            except StoreError as e:
                return {**self._status(scope, None, error=e.reason), "cancelled": cancelled}
            return {**self._status(scope, record), "cancelled": cancelled}

    def signed_json(self, provider, method, path, *, body=None, query=None, headers=None, cancel=None,
                    deadline_s=DEADLINE_S):
        """A signed request to one of this provider's gateway routes; returns the decoded JSON answer.

        Never bootstraps: no session raises ConnectionRequired, a session the gateway wants verified raises
        VerificationRequired. Error answers raise GatewayError with the typed contract fields only. The operation
        belongs to the clear generation it started in: once clear() runs it sends nothing more, and any answer
        that lands afterwards raises Superseded instead of being returned or acted on."""
        scope = self._scope(provider)
        config = scope.config
        op = _Op(provider, cancel, deadline_s, self._monotonic)
        method = str(method).strip().upper()
        if not isinstance(path, str) or not _PATH.match(path) or not config.allows(method, path):
            raise RequestRefused(provider, "route is not allowed", reason="route")
        url = config.base_url + path + self._query(provider, query)
        raw = self._body(provider, method, body)
        extra = self._extra_headers(provider, headers)
        record, generation = self._session_for_request(scope, op)
        if record.refresh_due(config, self._clock()):
            try:
                self._refresh(scope, op, generation)
            except (Cancelled, DeadlineExceeded):
                raise
            except SignedSessionError as e:  # the current session is still valid; keep using it
                logger.info("signed_session op=refresh provider=%s result=%s", provider, e.code)
            record, _ = self._session_for_request(scope, op, generation)
        session_retries = provider_retries = 0
        auth_retry = False
        while True:
            with scope.lock:
                self._fence(scope, generation, "request")
            response = self._signed_request(config, record, method, url, raw, extra, op)
            with scope.lock:
                self._fence(scope, generation, "request")
            contract = ErrorContract.parse(response.body) if response.status >= 300 else ErrorContract()
            if 200 <= response.status < 300:
                return self._json(provider, response.body)
            if contract.provider_retry(response.status):
                delay = provider_delay(response.retry_after, contract, self._clock())
                if provider_retries >= _PROVIDER_RETRIES or delay >= op.remaining():
                    raise ProviderUnavailable(provider, "provider unavailable", response.status, contract,
                                              retry_after(response.retry_after, self._clock())
                                              or contract.retry_after_seconds)
                provider_retries += 1
                self._wait(delay, op)
                continue
            if contract.request_auth_invalid(response.status):
                with scope.lock:
                    self._fence(scope, generation, "request")
                    latest = self._load(scope) or _Record()
                    if not auth_retry and latest.usable(self._clock()) and not latest.same_session(record):
                        auth_retry, record = True, latest
                        continue
                raise self._gateway_error(provider, "request signature refused", response, contract)
            action = contract.gateway_action(response.status)
            if not action:
                raise self._gateway_error(provider, "gateway request failed", response, contract)
            with scope.lock:
                self._fence(scope, generation, "request")
                latest = self._load(scope) or _Record()
                if latest.usable(self._clock()) and not latest.same_session(record) and not scope.blocked(latest):
                    if session_retries >= 1:
                        raise self._gateway_error(provider, "signed-session retry limit reached", response, contract)
                    session_retries, record = session_retries + 1, latest
                    continue
                if action == "bootstrap_session":
                    if latest.same_session(record):
                        scope.blocked_generation = ""
                        latest.clear()
                        self._save(scope, latest)
                    raise ConnectionRequired(provider, "session is no longer valid, Connect again", reason="invalid")
                if latest.same_session(record):
                    scope.blocked_generation = record.generation()
                raise VerificationRequired(provider, "gateway asks for verification, Connect again",
                                           reason="verify")

    # ---- internals ----

    def _scope(self, provider):
        scope = self._scopes.get(provider) if isinstance(provider, str) else None
        if scope is None:
            raise UnknownProvider(str(provider)[:16], "no signed session scope for this provider")
        return scope

    @staticmethod
    def _fence(scope, generation, what):
        """Raise Superseded when clear() ran after `generation` was read (scope.lock held). The counter only grows,
        so a clear followed by a reconnect to the very same session still fails the check."""
        if scope.clear_generation != generation:
            raise Superseded(scope.config.provider, f"{what} was superseded by clear")

    def _status(self, scope, record, error=""):
        config = scope.config
        now = self._clock()
        pending = scope.pending
        live_pending = pending is not None and pending.generation == scope.clear_generation \
            and now - pending.created_ns < PENDING_TTL_S * 1_000_000_000
        if error:
            state = "unavailable"
        elif record is not None and record.usable(now) and not scope.blocked(record):
            state = "connected"
        elif live_pending:
            state = "pending"
        elif record is not None and record.usable(now):
            state = "verification_required"
        elif record is not None and record.has_session():
            state = "expired"
        else:
            state = "not_connected"
        result = {"provider": config.provider, "state": state, "connected": state == "connected",
                  "expires_at": record.expires_at if record is not None and record.has_session() else "",
                  "pending_expires_at": _iso(pending.created_ns + PENDING_TTL_S * 1_000_000_000)
                  if live_pending and state == "pending" else "",
                  "app_version": config.app_version, "platform": config.platform}
        if error:
            result["error"] = error
        return result

    def _open_dir(self, provider, create):
        """An fd for state_dir: a real directory (not a symlink) owned by us with no group/other access."""
        path = self.state_dir
        if create:
            try:
                path.mkdir(mode=0o700, parents=True, exist_ok=False)
                os.chmod(path, 0o700, follow_symlinks=False)
            except FileExistsError:
                pass
            except OSError:
                raise StoreError(provider, "cannot create the signed session directory", reason="store_dir") \
                    from None
        try:
            fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        except FileNotFoundError:
            return None
        except OSError:
            raise StoreError(provider, "signed session directory is not a safe directory", reason="store_dir") \
                from None
        st = os.fstat(fd)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid() or st.st_mode & 0o077:
            os.close(fd)
            raise StoreError(provider, "signed session directory has unsafe ownership or permissions",
                             reason="store_dir")
        return fd

    def _load(self, scope):
        """The scope's record, or None when there is none yet. Caller holds scope.lock."""
        provider = scope.config.provider
        dir_fd = self._open_dir(provider, create=False)
        if dir_fd is None:
            return None
        try:
            name = scope_filename(scope.config)
            try:
                # A FIFO or device is refused before it is opened (opening a FIFO for reading waits for a writer);
                # O_NONBLOCK covers one swapped in after this check, and fstat below decides.
                if not stat.S_ISREG(os.stat(name, dir_fd=dir_fd, follow_symlinks=False).st_mode):
                    raise StoreError(provider, "signed session file is not a regular file", reason="store_file")
                fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=dir_fd)
            except FileNotFoundError:
                return None
            except OSError:
                raise StoreError(provider, "signed session file is not a regular file", reason="store_file") \
                    from None
            try:
                st = os.fstat(fd)
                if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or st.st_mode & 0o077 \
                        or st.st_size > _RECORD_MAX:
                    raise StoreError(provider, "signed session file has unsafe ownership, permissions or size",
                                     reason="store_file")
                raw = b""
                while len(raw) <= _RECORD_MAX:
                    chunk = os.read(fd, _RECORD_MAX + 1 - len(raw))
                    if not chunk:
                        break
                    raw += chunk
            finally:
                os.close(fd)
        finally:
            os.close(dir_fd)
        if len(raw) > _RECORD_MAX:
            raise StoreError(provider, "signed session file is too large", reason="store_file")
        try:
            record = _Record.decode(raw)
        except (ValueError, UnicodeDecodeError, RecursionError):
            raise StoreError(provider, "signed session file is malformed", reason="store_record") from None
        if not record.matches(scope.config):  # another scope's session never serves this one
            record.clear()
        return record

    def _load_for_write(self, scope):
        """The record with an install id and this scope's fields, written back when either was missing."""
        record = self._load(scope) or _Record()
        changed = record.normalize_scope(scope.config)
        if not record.install_id.strip():
            record.install_id = self._token(16)
            changed = True
        if changed:
            self._save(scope, record)
        return record

    def _save(self, scope, record):
        """Atomic 0600 write: a fresh temp file in the directory, fsync, rename over, fsync the directory."""
        provider = scope.config.provider
        dir_fd = self._open_dir(provider, create=True)
        name = scope_filename(scope.config)
        temp = f".{name}.{secrets.token_hex(8)}.tmp"
        try:
            fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600,
                         dir_fd=dir_fd)
            try:
                data = record.encode()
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
            raise StoreError(provider, "cannot write the signed session file", reason="store_write") from None
        finally:
            os.close(dir_fd)

    def _session_for_request(self, scope, op, generation=None):
        """The session to sign with and the clear generation it was read in. Given a `generation` (a later step
        of the same operation), a clear since then raises Superseded."""
        op.check()
        provider = scope.config.provider
        with scope.lock:
            if generation is None:
                generation = scope.clear_generation
            self._fence(scope, generation, "request")
            record = self._load(scope)
            if record is None or not record.has_session():
                raise ConnectionRequired(provider, "not connected", reason="not_connected")
            if not record.usable(self._clock()):
                record.clear()
                self._save(scope, record)
                raise ConnectionRequired(provider, "session expired, Connect again", reason="expired")
            if scope.blocked(record):
                raise VerificationRequired(provider, "gateway asks for verification, Connect again",
                                           reason="verify")
            return record, generation

    def _bootstrap(self, scope, record, op, generation):
        """GET bootstrap: a session (_Record) or a challenge (state, auth URL). exchange.rs perform_bootstrap."""
        config = scope.config
        provider = config.provider
        url = with_query(config.base_url + config.bootstrap,
                         (("app_version", config.app_version), ("install_id", record.install_id)))
        try:
            response = self._send(config, "GET", url, {}, b"", op)
        except NetworkError:
            op.check()
            with scope.lock:
                self._fence(scope, generation, "bootstrap")
            response = self._send(config, "GET", url, {}, b"", op)  # one retry, as perform_bootstrap does
        if not 200 <= response.status < 300:
            raise self._gateway_error(provider, "bootstrap failed", response, ErrorContract.parse(response.body))
        try:
            fields = object_fields(response.body, _RESPONSE_FIELDS)
        except (ValueError, UnicodeDecodeError, RecursionError):
            raise ProtocolError(provider, "bootstrap answer is not a signed session object") from None
        if fields.get("session_id") and fields.get("session_secret") and fields.get("expires_at"):
            return self._session_fields(provider, fields, "bootstrap")
        state = self._token(24)
        auth_url = fields.get("auth_url") or fields.get("challenge_url") or ""
        if auth_url:
            parts = self._gateway_url(config, auth_url, page=True)
            if parts is None:
                raise RequestRefused(provider, "verification URL is not on the gateway", reason="off_host")
            server_state = dict(parse_qsl(parts.query, keep_blank_values=True)).get("state", "").strip()
            if server_state:
                if not _TOKEN.match(server_state):
                    raise ProtocolError(provider, "verification URL carries a malformed state")
                state = server_state
            # The callback inside the page's cb parameter must carry the same state as the page itself.
            auth_url = with_query(auth_url, (("cb", callback_url(state)), ("state", state)))
        elif fields.get("challenge_id"):
            challenge = fields["challenge_id"]
            if not _TOKEN.match(challenge):
                raise ProtocolError(provider, "bootstrap returned a malformed challenge id")
            auth_url = with_query(config.base_url + config.challenge, (("id", challenge), ("cb", callback_url(state))))
        else:
            raise ProtocolError(provider, "bootstrap returned neither a session nor a verification challenge")
        if self._gateway_url(config, auth_url, page=True) is None:
            raise RequestRefused(provider, "verification URL is not on the gateway", reason="off_host")
        return state, auth_url

    def _exchange(self, scope, grant, digest, generation, op):
        """POST exchange for a consumed pending state; exchange.rs exchange_owned. Caller owns scope.exchanging."""
        config = scope.config
        provider = config.provider
        with scope.lock:
            if scope.clear_generation != generation:
                raise Superseded(provider, "exchange was superseded by clear")
            record = self._load_for_write(scope)
        body = json.dumps({"app_version": config.app_version, "grant": grant, "install_id": record.install_id,
                           "platform": config.platform}, separators=(",", ":")).encode()
        url = config.base_url + config.exchange
        for attempt in range(_EXCHANGE_ATTEMPTS):
            if attempt:
                with scope.lock:
                    self._fence(scope, generation, "exchange")
            response = self._send(config, "POST", url, {"Content-Type": "application/json"}, body, op)
            if response.status == 429 and attempt < _EXCHANGE_ATTEMPTS - 1:
                delay = min(max(retry_after(response.retry_after, self._clock()), 1), 300)
                if delay >= op.remaining():
                    raise self._gateway_error(provider, "session exchange rate limited", response,
                                              ErrorContract.parse(response.body))
                self._wait(delay, op)
                continue
            if not 200 <= response.status < 300:
                raise self._gateway_error(provider, "session exchange failed", response,
                                          ErrorContract.parse(response.body))
            break
        try:
            fields = object_fields(response.body, _RESPONSE_FIELDS)
        except (ValueError, UnicodeDecodeError, RecursionError):
            raise ProtocolError(provider, "session exchange answer is not a signed session object") from None
        if not (fields.get("session_id") and fields.get("session_secret") and fields.get("expires_at")):
            raise ProtocolError(provider, "session exchange answer is missing session fields")
        exchanged = self._session_fields(provider, fields, "session exchange")
        with scope.lock:
            if scope.clear_generation != generation:
                raise Superseded(provider, "exchange was superseded by clear")
            op.check()
            latest = self._load_for_write(scope)
            # A different session that landed meanwhile (or this very grant, again) is kept, with its verify block.
            # The pending state this exchange used was taken in complete(); one there now is a newer Connect's.
            if not (latest.usable(self._clock()) and (scope.completed_grant == digest
                                                      or not latest.same_session(record))):
                latest.session_id, latest.session_secret = exchanged.session_id, exchanged.session_secret
                latest.expires_at = exchanged.expires_at
                self._save(scope, latest)
                scope.completed_grant = digest
                scope.blocked_generation = ""
            logger.info("signed_session op=complete provider=%s result=session", provider)
            return self._status(scope, latest)

    def _refresh(self, scope, op, generation):
        """Signed POST refresh when the session expires within the hour; exchange.rs refresh. Single-flight.
        `generation` is the clear generation of the request that wants it: after a clear nothing is sent."""
        config = scope.config
        provider = config.provider
        op.check()
        with scope.lock:
            self._fence(scope, generation, "refresh")
            record = self._load(scope) or _Record()
            if not record.refresh_due(config, self._clock()):
                return
            if scope.refresh is not None:  # someone else is refreshing this session: take their outcome
                scope.refresh.wait(scope, op)
                return
            flight = scope.refresh = _Flight()
        try:
            body = json.dumps({"install_id": record.install_id}, separators=(",", ":")).encode()
            response = self._signed_request(config, record, "POST", config.base_url + config.refresh, body,
                                            {}, op)
            if not 200 <= response.status < 300:
                raise self._gateway_error(provider, "session refresh failed", response,
                                          ErrorContract.parse(response.body))
            try:
                fields = object_fields(response.body, _RESPONSE_FIELDS)
            except (ValueError, UnicodeDecodeError, RecursionError):
                raise ProtocolError(provider, "session refresh answer is not a signed session object") \
                    from None
            if fields.get("expires_at") and parse_time(fields["expires_at"]) is None:
                raise ProtocolError(provider, "session refresh answer has an unreadable expiry")
            if any(len(fields.get(k, "")) > _FIELD_MAX for k in ("session_id", "session_secret", "expires_at")):
                raise ProtocolError(provider, "session refresh answer has an oversized field")
            with scope.lock:
                self._fence(scope, generation, "refresh")
                op.check()
                latest = self._load(scope) or _Record()
                if latest.same_session(record):  # a newer grant or a clear wins over this answer
                    changed = False
                    for key in ("session_id", "session_secret", "expires_at"):
                        if fields.get(key) and getattr(latest, key) != fields[key]:
                            setattr(latest, key, fields[key])
                            changed = True
                    if changed:
                        self._save(scope, latest)
                logger.info("signed_session op=refresh provider=%s result=ok", provider)
            return
        except Exception as e:
            flight.error = e if isinstance(e, SignedSessionError) else ProtocolError(provider, "refresh failed")
            raise
        finally:
            with scope.lock:
                scope.refresh = None
                flight.done = True
                scope.cond.notify_all()

    def _session_fields(self, provider, fields, what):
        if parse_time(fields["expires_at"]) is None:
            raise ProtocolError(provider, f"{what} answer has an unreadable expiry")
        if any(len(fields[k]) > _FIELD_MAX for k in ("session_id", "session_secret", "expires_at")):
            raise ProtocolError(provider, f"{what} answer has an oversized field")
        return _Record(session_id=fields["session_id"], session_secret=fields["session_secret"],
                       expires_at=fields["expires_at"])

    def _signed_request(self, config, record, method, url, body, extra, op):
        signed = signed_headers(config, record.session_id, record.session_secret, method, url, body, self._clock(),
                                self._token(12))
        headers = dict(extra)  # the ticket first, so nothing can stand in for a signed header
        if body:
            headers["Content-Type"] = "application/json"
        headers.update(signed)
        return self._send(config, method, url, headers, body, op)

    @staticmethod
    def _gateway_url(config, url, page=False):
        """The parsed URL when it is on this scope's gateway: https, its host, the default port, no userinfo, no
        fragment, printable ASCII only. Requests must also stay under the base path; a verification page (`page`)
        may be anywhere on the gateway host."""
        if not isinstance(url, str) or len(url) > 4096 or not all(0x21 <= ord(ch) < 0x7F for ch in url):
            return None
        try:
            parts = urlsplit(url)
            port = parts.port
        except ValueError:
            return None
        base = urlsplit(config.base_url)
        if parts.scheme != "https" or parts.hostname != base.hostname or port not in (None, 443) \
                or "@" in parts.netloc or "\\" in url or parts.fragment or not parts.path.startswith("/"):
            return None
        if not page and not parts.path.startswith(base.path + "/"):
            return None
        return parts

    def _client(self):
        with self._http_lock:
            if self._http is None:
                session = requests.Session()
                session.cookies.set_policy(DefaultCookiePolicy(allowed_domains=[]))  # no cookies, ever
                session.max_redirects = 0
                self._http = session
            return self._http

    def _send(self, config, method, url, headers, body, op):
        """One bounded HTTPS exchange with the gateway. No redirects, no cookies, at most _RESPONSE_MAX bytes."""
        provider = config.provider
        if self._gateway_url(config, url) is None:
            raise RequestRefused(provider, "request URL is not on the gateway", reason="off_host")
        op.check()
        remaining = op.remaining()
        headers = {"Accept": "application/json", "User-Agent": f"Reef/{config.app_version}", **headers}
        try:
            response = self._client().request(
                method, url, headers=headers, data=body or None, allow_redirects=False, stream=True,
                timeout=(max(min(_CONNECT_TIMEOUT, remaining), 0.01), max(min(_READ_TIMEOUT, remaining), 0.01)))
        except requests.Timeout:
            raise DeadlineExceeded(provider, "gateway did not answer in time") from None
        except requests.RequestException:
            raise NetworkError(provider, "gateway unreachable") from None
        try:
            status = int(response.status_code)
            if 300 <= status < 400:
                raise RequestRefused(provider, "gateway redirect refused", reason="redirect")
            length = response.headers.get("Content-Length")
            if length and length.strip().isdigit() and int(length) > _RESPONSE_MAX:
                raise RequestRefused(provider, "gateway answer is too large", reason="size")
            chunks, size = [], 0
            try:
                for chunk in response.iter_content(65536):
                    op.check()
                    size += len(chunk)
                    if size > _RESPONSE_MAX:
                        raise RequestRefused(provider, "gateway answer is too large", reason="size")
                    chunks.append(chunk)
                op.check()  # a cancel or deadline that came with the last chunk (or an empty body) drops it too
            except requests.Timeout:
                raise DeadlineExceeded(provider, "gateway answer timed out") from None
            except requests.RequestException:
                raise NetworkError(provider, "gateway answer was cut off") from None
            return _Response(status, response.headers.get("Retry-After"), b"".join(chunks))
        finally:
            response.close()

    def _wait(self, seconds, op):
        op.check()
        if self._sleep is not None:
            self._sleep(seconds)
        else:
            end = self._monotonic() + seconds
            while (left := end - self._monotonic()) > 0:
                op.check()
                if op.cancel is not None:
                    op.cancel.wait(min(left, 0.05))
                else:
                    time.sleep(min(left, 0.05))
        op.check()

    def _gateway_error(self, provider, message, response, contract):
        return GatewayError(provider, message, response.status, contract,
                            retry_after(response.retry_after, self._clock()) or contract.retry_after_seconds)

    @staticmethod
    def _json(provider, raw):
        if not raw:
            return None
        try:
            return _loads(raw)
        except (ValueError, UnicodeDecodeError, RecursionError):
            raise ProtocolError(provider, "gateway answer is not JSON") from None

    @staticmethod
    def _query(provider, query):
        if not query:
            return ""
        if not isinstance(query, dict) or len(query) > 16:
            raise RequestRefused(provider, "query is not allowed", reason="query")
        items = []
        for key, value in query.items():
            if not isinstance(key, str) or not _QUERY_KEY.match(key) or isinstance(value, bool) \
                    or not isinstance(value, (str, int)) or len(str(value)) > 512:
                raise RequestRefused(provider, "query is not allowed", reason="query")
            items.append((key, str(value)))
        return "?" + urlencode(items, quote_via=quote)

    @staticmethod
    def _body(provider, method, body):
        if body is None:
            return b""
        if method == "GET":
            raise RequestRefused(provider, "GET carries no body", reason="body")
        try:
            raw = json.dumps(body, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()
        except (TypeError, ValueError):
            raise RequestRefused(provider, "body is not JSON", reason="body") from None
        if len(raw) > _BODY_MAX:
            raise RequestRefused(provider, "body is too large", reason="body")
        return raw

    @staticmethod
    def _extra_headers(provider, headers):
        """Callers may add the download ticket header and nothing else; signed headers are immutable."""
        result = {}
        for key, value in (headers or {}).items():
            if not isinstance(key, str) or key.lower() != "x-zarz-ticket" or not isinstance(value, str) \
                    or not _TICKET.match(value):
                raise RequestRefused(provider, "header is not allowed", reason="header")
            result["X-Zarz-Ticket"] = value
        return result


def _iso(ns):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ns // 1_000_000_000))


_default = None
_default_lock = threading.Lock()


def default_host():
    """The process-wide connection service the Blueprint and the four adapters use: Reef's own
    provider_connections service, never a SignedSessionHost (no gateway, no session records: the old ones in
    signed_sessions/ are left untouched). TIDAL's direct client keeps its private files in the fixed
    direct_provider_connections/tidal directory next to the history file. Built on first use; building it touches
    neither the disk nor the network (and creates no directory)."""
    global _default
    with _default_lock:
        if _default is None:
            import config
            from sources import provider_connections
            _default = provider_connections.ProviderConnections(
                tidal_dir=provider_connections.tidal_dir(config.HISTORY_FILE))
        return _default
