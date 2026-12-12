"""Typed playback failures: one `block` per kind of failure, so the UI can say what to do about it.

`classify(message)` reads yt-dlp / requests error text; `classify_exc(e)` also looks at the exception
type (a timeout is NETWORK whatever its text says). `GONE` is only final when every client said so
(sources/youtube.py decides that and raises a StreamError with the block set).
"""
import re
import socket

import requests

import log

BLOCKS = ("BOT_WALL", "NETWORK", "LOGIN_REQUIRED", "REGION", "RATE_LIMITED", "MEMBERS_OR_PAID", "GONE", "UNKNOWN")
# Not produced by classify(): the proxy's "the stream URL/file changed under a playing element" signal.
EXPIRED = "EXPIRED"
# Not produced by classify() either: a signed-session source (ProviderFailure) that the owner has to (re)connect.
CONNECTION_REQUIRED = "CONNECTION_REQUIRED"

# First match wins, so the specific ones come before "unavailable" (REGION's message also says
# "Video unavailable") and before NETWORK (a 429 page can mention a timeout).
_PATTERNS = [
    ("LOGIN_REQUIRED", r"sign in to confirm your age|age.?restricted|login required|inappropriate for some users"),
    ("BOT_WALL", r"not a bot|confirm you.?re"),
    ("MEMBERS_OR_PAID", r"members.?only|join this channel|requires payment|premium members|only a preview"),
    ("REGION", r"in your (?:country|region)|geo.?restrict"),
    ("RATE_LIMITED", r"try again later|\b429\b|too many requests|rate.?limit"),
    ("NETWORK", r"timed out|time ?out|connection (?:refused|reset|aborted)|remote ?disconnected|remote end closed"
                r"|name or service not known|nodename nor servname|name resolution|getaddrinfo"
                r"|network is unreachable|no route to host|\bssl\b|certificate verify|eof occurred"
                r"|max retries exceeded|failed to establish a new connection|broken pipe|unable to connect"),
    ("GONE", r"private|removed|unavailable|video is not available|does not exist|no longer available"
             r"|terminated|deleted"),
]
_COMPILED = [(block, re.compile(rx, re.I)) for block, rx in _PATTERNS]

HINTS = {
    "BOT_WALL": "YouTube is asking for a bot check — try mobile data or turn off VPN",
    "NETWORK": "Network problem — check your connection",
    "LOGIN_REQUIRED": "YouTube requires sign-in for this one",
    "REGION": "Not available in your region",
    "RATE_LIMITED": "YouTube is rate-limiting, try again in a minute",
    "MEMBERS_OR_PAID": "Members-only or paid content",
    "GONE": "This video was removed or is private",
    "UNKNOWN": "Couldn't play this one",
    EXPIRED: "The stream link expired — reloading",
    CONNECTION_REQUIRED: "Connect this service in the iPhone app's Settings",
}

_NETWORK_TYPES = (requests.ConnectionError, requests.Timeout, TimeoutError, socket.timeout, ConnectionError)


class StreamError(Exception):
    """A failure whose block is already known (e.g. GONE after every client said so)."""

    def __init__(self, block, message):
        super().__init__(message)
        self.block = block


# The signed-session sources (sources.SIGNED), by key: a ProviderFailure names one of these, nothing else.
PROVIDERS = {"am": "Amazon Music", "dz": "Deezer", "qb": "Qobuz", "td": "Tidal"}
_PROVIDER_CODES = ("connection_required", "verification_required", "stream_refused", "source_unavailable",
                   "dependency_missing")
_WORD = re.compile(r"[a-z0-9_]{1,64}")
_GONE = re.compile(r"(?:track_)?not_(?:found|streamable|available)|track_unavailable|preview")
# A source's own message is shown only when it can't be carrying a URL, a path, a key or anything long.
_UNSAFE_TEXT = re.compile(r"[a-z][a-z0-9+.-]*:/|[\\/](?:tmp|var|private|users|home|data|opt|etc|proc)\b|[0-9a-f]{24}"
                          r"|[\x00-\x1f\x7f]", re.I)
_PROVIDER_MESSAGES = {
    "connection_required": "{name} isn't connected",
    "verification_required": "{name} asks to verify again",
    "stream_refused": "{name} can't play this song",
    "dependency_missing": "{name} needs a tool the Reef server doesn't have",
    "source_unavailable": "{name} is unavailable right now",
}
_PROVIDER_HINTS = {
    "connection_required": "Connect {name} in the iPhone app's Settings.",
    "verification_required": "Choose Verify Again for {name} in the iPhone app's Settings.",
    "stream_refused": "Try another song.",
    "dependency_missing": "Install the missing tool on the Reef server (its log names it).",
    "source_unavailable": "Try again in a moment.",
}
# connection_required because the provider isn't set up on this Reef server (reason setup_required, or TIDAL's
# config_invalid): Connect can't help, so the text points at the server's setup instead. Fixed per provider.
_SETUP_REASONS = ("setup_required", "config_invalid")
_SETUP_MESSAGES = {
    "am": "Amazon Music needs approved developer access before Reef can play it",
    "dz": "Deezer full-length playback isn't available to Reef",
    "qb": "Qobuz needs partner API keys before Reef can use it",
    "td": "Tidal isn't set up on this Reef server",
}
_SETUP_HINTS = {
    "am": "Reef has no approved Amazon Music access yet. Play this song from another source.",
    "dz": "Deezer offers catalog data, not full-track playback for apps. Play this song from another source.",
    "qb": "Reef has no Qobuz partner keys yet. Play this song from another source.",
    "td": "On the Reef server, run tools/configure_tidal.py and restart Reef; then link Tidal in the iPhone app's "
          "Settings.",
}


class ProviderFailure(StreamError):
    """A signed-session source's failure, bound to that source where the server called it (sources.failure): the
    typed fields the iPhone app reads ({error, code, provider, reason, status, retry_after, retryable, hint}, as in
    connection_api) plus `block` and `retry_mode`. Its text is fixed per code unless the source's own message is
    plainly safe; never a URL, a path, a ticket or a key."""

    def __init__(self, provider, code, reason="", status=0, retry_after=0, retry_mode="", text=""):
        if provider not in PROVIDERS:
            raise ValueError("not a signed-session source")
        self.provider = provider
        self.code = code if code in _PROVIDER_CODES else "source_unavailable"
        self.reason = reason.lower() if isinstance(reason, str) and _WORD.fullmatch(reason.lower()) else ""
        self.status = status if isinstance(status, int) and not isinstance(status, bool) and 0 <= status < 1000 else 0
        wait = retry_after if isinstance(retry_after, (int, float)) and not isinstance(retry_after, bool) else 0
        self.retry_after = int(min(max(wait, 0), 86400)) if wait == wait else 0  # NaN -> 0
        self.retry_mode = retry_mode if isinstance(retry_mode, str) and _WORD.fullmatch(retry_mode) else ""
        name = PROVIDERS[provider]
        setup = self.code == "connection_required" and self.reason in _SETUP_REASONS
        if self.reason == "superseded":
            message = f"{name} was disconnected, cleared or turned off meanwhile"
        elif setup:
            message = _SETUP_MESSAGES[provider]
        elif self.reason == "off":
            message = f"{name} is off"
        else:
            shown = log.redact(str(text or ""))
            safe = 0 < len(shown) <= 200 and not _UNSAFE_TEXT.search(shown) and self.reason != "internal"
            message = shown if safe else _PROVIDER_MESSAGES[self.code].format(name=name)
        self.hint = _SETUP_HINTS[provider] if setup else _PROVIDER_HINTS[self.code].format(name=name)
        super().__init__(self._block(), message)

    def _block(self):
        if self.code in ("connection_required", "verification_required"):
            return CONNECTION_REQUIRED
        if self.status == 429 or self.reason in ("rate_limited", "too_many_requests"):
            return "RATE_LIMITED"
        if self.reason in ("network", "network_error", "deadline", "timeout"):
            return "NETWORK"
        if self.code == "stream_refused" and _GONE.fullmatch(self.reason):
            return "GONE"
        return "UNKNOWN"

    @property
    def retryable(self):
        if self.code in ("connection_required", "verification_required", "dependency_missing"):
            return False
        if self.code == "stream_refused":
            return self.reason == "expired"
        return self.reason not in ("off", "internal") or self.status in (429, 503)

    @property
    def http_status(self):
        """409 to (re)connect or for work a disconnect/clear ended, 429 / 503 / 504 as the service said, else 502;
        never 401 (that is Reef's own password)."""
        if self.code in ("connection_required", "verification_required") or self.reason in ("superseded",
                                                                                              "cancelled"):
            return 409
        if self.status == 429:
            return 429
        if self.status == 503 or self.reason == "provider_unavailable":
            return 503
        if self.reason == "deadline":
            return 504
        return 502

    def body(self):
        return {"error": str(self), "block": self.block, "hint": self.hint, "code": self.code,
                "provider": self.provider, "reason": self.reason, "status": self.status,
                "retry_after": self.retry_after, "retry_mode": self.retry_mode, "retryable": self.retryable}


def classify(message):
    text = str(message or "")
    for block, rx in _COMPILED:
        if rx.search(text):
            return block
    return "UNKNOWN"


def classify_exc(e):
    if isinstance(e, StreamError):
        return e.block
    if isinstance(e, _NETWORK_TYPES):
        return "NETWORK"
    return classify(e)


def hint(block):
    return HINTS.get(block, HINTS["UNKNOWN"])


def message(err, limit=None):
    """An exception's (or a message's) text fit to show or log: secrets masked first, then cut to `limit`, so the
    cut can't keep part of a password or token that the full text would have masked."""
    return log.redact(str(err))[:limit]


def payload(err, block=None):
    """{error, block, hint} for an exception or a message; `block` overrides the classification, which reads the
    raw text (the redacted one could hide a word it matches)."""
    if isinstance(err, ProviderFailure):
        return err.body()
    block = block or (classify_exc(err) if isinstance(err, BaseException) else classify(err))
    return {"error": message(err, 300), "block": block, "hint": hint(block)}
