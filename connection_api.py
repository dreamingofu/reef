"""Connections API for the Amazon Music, Deezer, Qobuz and Tidal sources: a Flask Blueprint.

The owner sees each provider's connection state in the app's Settings. The default host is Reef's own service
(sources/provider_connections.py): TIDAL links through Reef's direct client (the owner's own TIDAL app, TIDAL's
official OAuth 2.1 PKCE sign-in, callback reef://provider-oauth/td handled by the iPhone app); Amazon Music, Deezer
and Qobuz report a fixed setup state and Connect answers a typed `setup_required` (docs/sources/direct_providers.md).
Every row carries `connection_service: "reef-direct-v1"`, the marker the iPhone app checks before it ever POSTs a
Connect. Only TIDAL may answer Connect with a pending sign-in, and only with an authorize URL that is exactly TIDAL's
official one for this sign-in (verified here, whatever the host said); anything else pending is refused. Complete
takes exactly {state, code} and hands it to TIDAL's client only (a legacy verification grant is refused before the
host is asked); Cancel takes exactly {state}. Routes and DTOs are in docs/sources/connections.md.

Fixed to the four provider keys; no route takes a host, a path or a method from the client, so nothing here is a
proxy. Reading the list never connects: only an explicit POST .../connect may start a sign-in. Answers carry public
status fields only (never a token, a code, an account, a verifier, the install id, a signature or a ticket) and are
never cached (no-store). Errors are typed JSON built from fixed text and public fields, never from an exception's
text or a request body. State-changing routes rely on the app-wide cross-site guard (`app.refuse_cross_site`), which
runs before any blueprint view.

Not registered by itself: `create_blueprint(host=None, invalidate=None)` builds it, and the app registers it once
the provider adapters are wired in. `invalidate(key)` is the app's hook for a connection change (a Disconnect, or a
Connect / Complete that ends connected): it drops that provider's source caches and the streamer's cached entries
for its tracks; old session records are never touched. With no `host`, the process-wide default host is
looked up on the first request, so importing or building the blueprint touches neither the disk nor the network.
"""
import json
import logging
import re
from urllib.parse import urlsplit

from flask import Blueprint, jsonify, request

from sources import provider_connections, signed_session, tidal_direct

logger = logging.getLogger(__name__)

PROVIDERS = {"am": "Amazon Music", "dz": "Deezer", "qb": "Qobuz", "td": "TIDAL"}
# The states the installed app knows. `pending` is shown only for TIDAL's own sign-in.
STATES = ("connected", "pending", "verification_required", "expired", "not_connected", "unavailable")
SERVICE = provider_connections.SERVICE
SETUP = provider_connections.SETUP
SETUP_REASONS = provider_connections.SETUP_REASONS
_BODY_MAX = 8 * 1024
_STATE = tidal_direct.STATE                          # 32 random bytes, base64url without padding (43 characters)
_AUTH_CODE = re.compile(r"[\x21-\x7e]{1,2048}\Z")     # TIDAL's authorization code: visible ASCII
_CLIENT_ID = tidal_direct.CLIENT_ID
_CHALLENGE = re.compile(r"[A-Za-z0-9_-]{43}\Z")
_AUTH_URL_MAX = 2048
_CODE = re.compile(r"[a-z0-9_]{1,64}\Z")
_TIME = re.compile(r"[0-9TZ:.+-]{0,40}\Z")


class BadRequest(Exception):
    """The request itself is refused (shape, size, type); the message is fixed text."""


# ---- public status ----

def _row(key, status):
    """The public row for one provider: fixed keys, checked types, nothing else from the host's dict. A pending
    state shows only for TIDAL with its expiry (anything else pending shows as unavailable); `setup` is the
    provider's fixed entry for the setup reason the host names, when it is one of that provider's own."""
    status = status if isinstance(status, dict) else {}
    state = status.get("state")
    error = status.get("error")
    pending_expires = _time(status.get("pending_expires_at")) if state == "pending" else ""
    if state == "pending" and not (key == "td" and pending_expires):
        state, error = "unavailable", "challenge_refused"
    elif state not in STATES:
        state = "unavailable"
    row = {"key": key, "name": PROVIDERS[key], "state": state, "connected": state == "connected",
           "expires_at": _time(status.get("expires_at")) if state == "connected" else "",
           "pending_expires_at": pending_expires if state == "pending" else "",
           "connection_service": SERVICE,
           "authorization": "linked" if key == "td" and state == "connected" else "none"}
    if key == "td":
        row["playback"] = "unverified"  # a linked account is not proof of full audio
    if state == "unavailable":
        row["error"] = error if isinstance(error, str) and _CODE.match(error) else "status_unavailable"
        setup = SETUP_REASONS[key].get(status.get("setup_reason"))
        if row["error"] == "setup_required" and setup:
            row["setup"] = {k: setup[k] for k in ("reason", "catalog", "full_audio", "message", "hint")}
    return row


def _time(value):
    return value if isinstance(value, str) and _TIME.match(value) else ""


def verified_auth_url(url, state):
    """`url` when it is exactly TIDAL's official authorize URL for a PKCE sign-in whose state is `state`, else None:
    https, host login.tidal.com (no port, user or password), path /authorize, no fragment or backslash, and a query
    of exactly response_type=code, a client id, redirect_uri=reef://provider-oauth/td, scope "user.read playback",
    code_challenge_method=S256, a 43-character S256 challenge and this state, in tidal_direct's canonical encoding
    (so a duplicate, unknown, reordered or percent-encoded field name never passes)."""
    if not isinstance(url, str) or not isinstance(state, str) or not _STATE.match(state) \
            or len(url) > _AUTH_URL_MAX or not url.isascii() or "\\" in url or "#" in url \
            or any(c <= " " or c == "\x7f" for c in url):
        return None
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError:
        return None
    if parts.scheme != "https" or parts.netloc != "login.tidal.com" or parts.hostname != "login.tidal.com" \
            or port is not None or parts.username is not None or parts.password is not None \
            or parts.path != "/authorize" or parts.fragment or url.count("?") != 1 \
            or not url.startswith(tidal_direct.AUTHORIZE_URL + "?"):
        return None
    fields = {}
    for pair in parts.query.split("&"):
        name, eq, value = pair.partition("=")
        if not eq or name in fields:
            return None
        fields[name] = value
    client_id, challenge = fields.get("client_id", ""), fields.get("code_challenge", "")
    if not _CLIENT_ID.match(client_id) or not _CHALLENGE.match(challenge) or fields.get("state") != state:
        return None
    return url if url == tidal_direct.authorize_url(client_id, state, challenge) else None


# ---- request bodies ----

def _json_body(required, allow_empty=False):
    """The request's JSON object with exactly the `required` string fields (bounded ASCII), else BadRequest."""
    if request.args or request.query_string:
        raise BadRequest("no query parameters on this route")
    if (request.content_length or 0) > _BODY_MAX:
        raise BadRequest("body is too large")
    raw = request.stream.read(_BODY_MAX + 1)
    if not raw:
        if allow_empty:
            return {}
        raise BadRequest("a JSON body is required")
    if len(raw) > _BODY_MAX:
        raise BadRequest("body is too large")
    if request.mimetype != "application/json":
        raise BadRequest("body must be application/json")
    if not raw.isascii():
        raise BadRequest("body must be ASCII JSON")

    def pairs(items):
        keys = [k for k, _ in items]
        if len(keys) != len(set(keys)):
            raise BadRequest("duplicate field")
        return dict(items)

    try:
        body = json.loads(raw, object_pairs_hook=pairs, parse_constant=_no_constant)
    except (ValueError, RecursionError):
        raise BadRequest("body is not JSON") from None
    if not isinstance(body, dict):
        raise BadRequest("body must be a JSON object")
    if allow_empty and not body:
        return {}
    if set(body) != set(required) or not all(isinstance(body[k], str) for k in required):
        raise BadRequest("body must have exactly the fields " + ", ".join(required))
    return body


def _no_constant(name):
    raise ValueError(name)


def _state(body):
    if not _STATE.match(body["state"]):
        raise BadRequest("state is malformed")
    return body["state"]


# ---- errors ----

_HTTP = {"unknown_provider": 404, "setup_required": 409, "pending_state": 409, "connection_required": 409,
         "verification_required": 409, "auth_refused": 409, "cancelled": 409, "superseded": 409,
         "provider_unavailable": 503, "gateway_error": 502, "request_refused": 502, "protocol_error": 502,
         "network_error": 502, "deadline_exceeded": 504, "store_error": 500}
_HINTS = {
    "pending_state": "Connect {name} again from the iPhone app.",
    "connection_required": "Connect {name} in the iPhone app's Settings.",
    "verification_required": "Link {name} again in the iPhone app's Settings.",
    "auth_refused": "Connect {name} again from the iPhone app.",
    "cancelled": "Try again.",
    "superseded": "{name} was disconnected or connected again meanwhile. Connect again.",
    "provider_unavailable": "{name} is unavailable right now. Try again in a moment.",
    "gateway_error": "{name} refused the request. Try again later.",
    "request_refused": "Reef refused {name}'s answer. Try again later.",
    "protocol_error": "{name} answered something Reef doesn't understand. Reef may need an update.",
    "network_error": "Couldn't reach {name}. Try again.",
    "deadline_exceeded": "{name} didn't answer in time. Try again.",
    "store_error": "Reef couldn't read or write its private {name} files. Check the Reef server's storage.",
}
_MESSAGES = {
    "pending_state": "That {name} sign-in can't be used",
    "connection_required": "{name} isn't connected",
    "verification_required": "{name} asks to link again",
    "auth_refused": "{name} refused the sign-in",
    "cancelled": "The connection attempt was cancelled",
    "superseded": "The connection attempt was superseded",
    "provider_unavailable": "{name} is unavailable",
    "gateway_error": "{name} refused the request",
    "request_refused": "Reef refused {name}'s answer",
    "protocol_error": "{name}'s answer couldn't be read",
    "network_error": "{name} is unreachable",
    "deadline_exceeded": "{name} timed out",
    "store_error": "Reef's private {name} files are unavailable",
}
_RETRYABLE = {"provider_unavailable", "network_error", "deadline_exceeded", "cancelled"}


def error_response(code, key, *, http=None, reason="", status=0, retry_after=0, retryable=None, message=None,
                   hint=None):
    """A typed error answer: {error, code, provider, reason, status, retry_after, retryable, hint}."""
    name = PROVIDERS.get(key, "")
    reason = reason.lower() if isinstance(reason, str) else ""
    body = {"error": message or _MESSAGES.get(code, "The connection request failed").format(name=name),
            "code": code, "provider": key if key in PROVIDERS else "",
            "reason": reason if _CODE.match(reason) else "",
            "status": status if isinstance(status, int) and 0 <= status < 1000 else 0,
            "retry_after": min(max(int(retry_after or 0), 0), 86400) if isinstance(retry_after, int) else 0,
            "retryable": bool(code in _RETRYABLE if retryable is None else retryable),
            "hint": hint if hint is not None else _HINTS.get(code, "Try again.").format(name=name)}
    return jsonify(body), http or _HTTP.get(code, 500)


def setup_required(key, reason=""):
    """The typed 409 for a provider Reef can't connect yet: the fixed text of its setup `reason` (default: its
    own setup reason), never retryable."""
    setup = SETUP_REASONS[key].get(reason) or SETUP[key]
    return error_response("setup_required", key, reason=setup["reason"], retryable=False, message=setup["message"],
                          hint=setup["hint"])


_TD_SETUP = {"setup_required": "client_id_required", "config_invalid": "config_invalid"}


def _host_error(key, e):
    if isinstance(e, tidal_direct.TidalDirectError):
        if e.code == "setup_required":
            return setup_required(key, _TD_SETUP.get(e.reason, ""))
        retry_after = e.retry_after if type(e.retry_after) is int else 0
        http = 429 if e.status == 429 else None
        return error_response(e.code if e.code in _HTTP else "provider_unavailable", key, http=http,
                              reason=e.reason if isinstance(e.reason, str) else "",
                              status=e.status if type(e.status) is int else 0, retry_after=retry_after,
                              retryable=bool(e.retryable))
    if isinstance(e, provider_connections.SetupRequired):
        return setup_required(key, e.reason if e.reason in SETUP_REASONS[key] else "")
    if isinstance(e, provider_connections.ProviderConnectionError):
        return error_response(e.code, key, reason=e.reason if isinstance(e.reason, str) else "")
    if isinstance(e, signed_session.GatewayError):
        retryable = isinstance(e, signed_session.ProviderUnavailable) or e.status == 429 or bool(e.retryable)
        http = 429 if e.status == 429 else None
        return error_response(e.code, key, http=http, reason=e.reason, status=e.status,
                              retry_after=e.retry_after if isinstance(e.retry_after, int) else 0, retryable=retryable)
    if isinstance(e, signed_session.SignedSessionError):
        return error_response(e.code, key, reason=e.reason if isinstance(e.reason, str) else "")
    logger.warning("connections: unexpected %s for provider=%s", type(e).__name__, key)
    return error_response("internal_error", key, http=500, message="The connection request failed",
                          hint="Try again. If it keeps failing, check Reef's log.")


def _challenge_refused(key):
    logger.warning("connections: sign-in page refused provider=%s", key)
    return error_response("protocol_error", key, reason="challenge_refused", retryable=False,
                          message=f"Reef refused {PROVIDERS[key]}'s sign-in page",
                          hint="Update Reef on the server.")


# ---- the blueprint ----

def create_blueprint(host=None, invalidate=None):
    """The connections blueprint. `host` defaults to signed_session.default_host() (looked up per request; Reef's
    own service). `invalidate(key)` runs after every Disconnect and after a Connect or Complete that left the
    provider connected (nothing resolved under the old state plays on)."""
    bp = Blueprint("connections", __name__)

    def current():
        return host if host is not None else signed_session.default_host()

    def known(key):
        return key in PROVIDERS

    def invalidated(key, after):
        """None when `invalidate(key)` ran (or there is none), else the typed 500 saying what happened `after`."""
        if invalidate is None:
            return None
        try:
            invalidate(key)
        except Exception as e:
            logger.warning("connections: invalidate failed provider=%s (%s)", key, type(e).__name__)
            return error_response("invalidate_failed", key, http=500, retryable=True,
                                  message=f"{PROVIDERS[key]} was {after}, but Reef couldn't drop its cached streams",
                                  hint="Disconnect and connect again." if after == "connected" else
                                  "Disconnect again.")
        return None

    def unknown():
        return error_response("unknown_provider", "", message="No such service", hint="Reef connects Amazon Music, "
                              "Deezer, Qobuz and TIDAL.")

    @bp.after_request
    def no_store(response):
        response.headers["Cache-Control"] = "no-store"
        response.headers["Pragma"] = "no-cache"
        return response

    @bp.errorhandler(BadRequest)
    def bad_request(e):
        key = (request.view_args or {}).get("key", "")
        return error_response("bad_request", key if known(key) else "", http=400, message=str(e),
                              hint="Update the app.", retryable=False)

    @bp.get("/api/connections")
    def list_connections():
        if request.args or request.query_string:
            raise BadRequest("no query parameters on this route")
        rows = []
        for key in PROVIDERS:
            try:
                status = current().status(key)
            except Exception as e:  # one provider's failure never hides the other rows
                logger.warning("connections: status failed provider=%s (%s)", key, type(e).__name__)
                status = {"state": "unavailable", "error": "status_failed"}
            rows.append(_row(key, status))
        return jsonify({"connections": rows})

    @bp.post("/api/connections/<key>/connect")
    def connect(key):
        if not known(key):
            return unknown()
        _json_body((), allow_empty=True)
        try:
            status = current().connect(key)
        except Exception as e:
            return _host_error(key, e)
        if not isinstance(status, dict):
            return _challenge_refused(key)
        if status.get("state") == "pending" or "auth_url" in status or "oauth_state" in status:
            # Only TIDAL's own sign-in, with exactly its official authorize URL for this very state.
            state = status.get("oauth_state")
            url = verified_auth_url(status.get("auth_url"), state) if key == "td" else None
            row = _row(key, status)
            if url is None or status.get("state") != "pending" or row["state"] != "pending":
                return _challenge_refused(key)
            return jsonify({"connection": row, "auth_url": url, "state": state})
        row = _row(key, status)
        if row["state"] == "connected":
            failed = invalidated(key, "connected")
            if failed is not None:
                return failed
        return jsonify({"connection": row})

    @bp.post("/api/connections/<key>/complete")
    def complete(key):
        if not known(key):
            return unknown()
        body = _json_body(("state", "code"))
        state = _state(body)
        if not _AUTH_CODE.match(body["code"]):
            raise BadRequest("code is malformed")
        if key != "td":
            return setup_required(key)  # nothing to complete: never passed on
        try:
            status = current().complete(key, state=state, code=body["code"])
        except Exception as e:
            return _host_error(key, e)
        row = _row(key, status)
        if row["state"] == "connected":
            failed = invalidated(key, "connected")
            if failed is not None:
                return failed
        return jsonify({"connection": row})

    @bp.delete("/api/connections/<key>")
    def disconnect(key):
        if not known(key):
            return unknown()
        if request.args or request.query_string:
            raise BadRequest("no query parameters on this route")
        try:
            status = current().clear(key)
        except Exception as e:
            return _host_error(key, e)
        failed = invalidated(key, "disconnected")
        if failed is not None:
            return failed
        return jsonify({"connection": _row(key, status)})

    @bp.delete("/api/connections/<key>/pending")
    def cancel_pending(key):
        if not known(key):
            return unknown()
        state = _state(_json_body(("state",)))
        try:
            if key == "td":
                result = current().cancel_pending(key, state=state)
                cancelled = isinstance(result, dict) and result.get("cancelled") is True
            else:  # nothing is ever pending: the host's verification state is never touched
                result, cancelled = current().status(key), False
        except Exception as e:
            return _host_error(key, e)
        return jsonify({"connection": _row(key, result), "cancelled": cancelled})

    return bp
