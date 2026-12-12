"""Reef's own connection service for Amazon Music, Deezer, Qobuz and Tidal (server side only).

This is what `signed_session.default_host()` hands the connections Blueprint and the four adapters: Reef's own
service, not the retired third-party signed gateway (that protocol stays in signed_session.SignedSessionHost as an
offline reference only; nothing at runtime selects it).

- TIDAL (`td`) is Reef's direct client (sources/tidal_direct.py): the owner's own TIDAL app (a client id set up on
  this server by tools/configure_tidal.py), TIDAL's official OAuth 2.1 PKCE sign-in, and its official track
  manifests. Until the client id is set up its row is `unavailable` with setup reason `client_id_required`.
- Amazon Music, Deezer and Qobuz: Reef has no developer access or approved playback for them
  (docs/sources/direct_providers.md), so each reports a fixed, honest setup state: `unavailable`, never connected,
  with the provider's own setup reason. Connect asks for setup instead of opening any page.

A signed request (`signed_json`, the old gateway's ticket/download protocol) is refused for every provider, TIDAL
too, before anything is sent: TIDAL's audio comes only through `tidal_manifest`.

Importing or building this touches neither the disk nor the network; the TIDAL client is built on first use, and
its status reads its own private directory without creating anything. The old signed-session records next to the
history file are never opened, read as credentials, rewritten or deleted. The adapter-facing surface is the old
host's (status / connect / complete / clear / cancel_pending / signed_json) plus `tidal_manifest` /
`tidal_is_current`; errors carry typed `code` / `provider` / `reason` fields (a refused signed request is
`connection_required` with reason `setup_required`; TIDAL's own are tidal_direct.TidalDirectError).
"""
import os
import threading

PROVIDERS = ("am", "dz", "qb", "td")
SERVICE = "reef-direct-v1"  # the public rows' connection_service marker: this server's own direct connections
# The private directories, fixed next to the history file (never the old signed_sessions/): DIRECT_DIR (0700,
# made only by the local setup CLI) holds one 0700 directory per provider. Git-ignored; never in a source artifact.
DIRECT_DIR = "direct_provider_connections"
TIDAL_DIR = "tidal"

# One fixed entry per provider: the reason code, whether Reef's existing public catalog reads (search, song
# details) still work without a connection, and the text shown to the owner. Nothing here comes from a request or
# from a provider's answer. `full_audio` is False for all four: none of them has proven full-length playback.
SETUP = {
    "am": {"reason": "api_access_required", "catalog": True, "full_audio": False,
           "message": "Amazon Music needs approved developer access before Reef can play it",
           "hint": "Amazon Music's Web API is a closed beta for approved developers, and Reef has no access yet. "
                   "Search and song details still work."},
    "dz": {"reason": "playback_contract_unavailable", "catalog": True, "full_audio": False,
           "message": "Deezer full-length playback isn't available to Reef",
           "hint": "Deezer's public API offers catalog data, not full-track playback for apps. Search and song "
                   "details still work; play these songs from another source."},
    "qb": {"reason": "partner_keys_required", "catalog": False, "full_audio": False,
           "message": "Qobuz needs partner API keys before Reef can use it",
           "hint": "Qobuz issues an app ID and secret only through its API partnership program, and Reef has none "
                   "yet. Qobuz search and playback stay unavailable until then."},
    "td": {"reason": "client_id_required", "catalog": True, "full_audio": False,
           "message": "TIDAL isn't set up on this Reef server",
           "hint": "On the Reef server, run tools/configure_tidal.py with your TIDAL app's client ID, register "
                   "reef://provider-oauth/td as that app's redirect URI, and restart Reef. Then link TIDAL in the "
                   "iPhone app's Settings. Search and song details still work."},
}
# TIDAL's other setup state: a client id file exists but can't be used.
TD_CONFIG_INVALID = {"reason": "config_invalid", "catalog": True, "full_audio": False,
                     "message": "TIDAL's setup on this Reef server is unusable",
                     "hint": "On the Reef server, run tools/configure_tidal.py again with your TIDAL app's client ID "
                             "and restart Reef. Search and song details still work."}
# key -> {setup reason: entry}: the only setup reasons a row may carry.
SETUP_REASONS = {key: {entry["reason"]: entry} for key, entry in SETUP.items()}
SETUP_REASONS["td"][TD_CONFIG_INVALID["reason"]] = TD_CONFIG_INVALID

# TidalDirect's unavailable `error` -> (row error, setup reason). Store failures aren't a setup state.
_TD_ERRORS = {"setup_required": ("setup_required", "client_id_required"),
              "config_invalid": ("setup_required", "config_invalid")}


class ProviderConnectionError(Exception):
    """A typed refusal; every message is fixed text and public fields."""
    code = "provider_connection_error"

    def __init__(self, provider, message, reason=""):
        super().__init__(f"{provider}: {message}")
        self.provider = provider
        self.reason = reason


class UnknownProvider(ProviderConnectionError):
    code = "unknown_provider"


class SetupRequired(ProviderConnectionError):
    """The provider can't be connected until Reef has its access (reason: the provider's SETUP reason, or
    grant_refused for a verification grant)."""
    code = "setup_required"


class ConnectionRequired(ProviderConnectionError):
    """No usable connection for a signed request (reason: setup_required). The adapters map it by its code."""
    code = "connection_required"


class ProviderConnections:
    """The four providers' connection state: TIDAL through its one direct client (private directory `tidal_dir`,
    or an injected `tidal` client for tests), the other three fixed. Without either, TIDAL is fixed too."""

    def __init__(self, tidal_dir=None, tidal=None):
        self._tidal_dir = os.fspath(tidal_dir) if tidal_dir is not None else None
        self._tidal = tidal
        self._lock = threading.Lock()

    def status(self, provider):
        """Public connection state: TIDAL's own, else unavailable with the provider's fixed setup reason."""
        client = self._td(provider)
        if client is not None:
            return _td_status(client.status())
        setup = self._setup(provider)
        return {"provider": provider, "state": "unavailable", "connected": False, "expires_at": "",
                "pending_expires_at": "", "error": "setup_required", "setup_reason": setup["reason"]}

    def connect(self, provider, *, cancel=None, deadline_s=None, **_):
        """The owner chose Connect. TIDAL: its status plus `auth_url` / `oauth_state` while its PKCE sign-in is
        pending (no network). Others: there is no page to open and no session to make; raises SetupRequired."""
        client = self._td(provider)
        if client is not None:
            return _td_status(client.connect(cancel=cancel, **_deadline(deadline_s)))
        setup = self._setup(provider)
        raise SetupRequired(provider, "setup is required", reason=setup["reason"])

    def complete(self, provider, state=None, code=None, *, grant=None, cancel=None, deadline_s=None, **_):
        """TIDAL's callback (`state`, `code`): the direct client exchanges the code. A legacy verification grant,
        and anything for the other three, is refused unread."""
        client = self._td(provider)
        if client is not None and grant is None:
            return _td_status(client.complete(state, code, cancel=cancel, **_deadline(deadline_s)))
        self._setup(provider)
        raise SetupRequired(provider, "verification grants are not accepted", reason="grant_refused")

    def clear(self, provider):
        """Disconnect. TIDAL: its client forgets the session (token file removed, every result in flight dropped).
        Others: there is no session to forget. Old signed-session records are left exactly as they are."""
        client = self._td(provider)
        if client is not None:
            return _td_status(client.clear())
        return self.status(provider)

    def cancel_pending(self, provider, state=None):
        """Cancel TIDAL's pending sign-in whose callback carries `state` (also fences its completion in flight).
        Others: none is ever pending, so nothing is cancelled (safe to repeat)."""
        client = self._td(provider)
        if client is not None:
            result = client.cancel_pending(state)
            return {**_td_status(result), "cancelled": result.get("cancelled") is True}
        return {**self.status(provider), "cancelled": False}

    def signed_json(self, provider, method=None, path=None, **_):
        """A signed request from an adapter: refused for every provider (TIDAL too) before anything is sent."""
        self._setup(provider)
        raise ConnectionRequired(provider, "no usable connection", reason="setup_required")

    def tidal_manifest(self, native_id, quality, *, expected_s, cancel=None, deadline_s=None):
        """TIDAL's official FULL DASH manifest of one track (tidal_direct.TidalDirect.manifest): parse_mpd's info
        plus `auth_generation`. Raises tidal_direct.TidalDirectError subclasses (SetupRequired when not set up)."""
        client = self._td("td")
        if client is None:
            from sources import tidal_direct
            raise tidal_direct.SetupRequired("TIDAL isn't set up on this server", reason="setup_required")
        return client.manifest(native_id, quality, expected_s=expected_s, cancel=cancel, **_deadline(deadline_s))

    def tidal_is_current(self, generation):
        """Whether `generation` (a manifest's auth_generation) still belongs to TIDAL's live linked session. No
        network, no disk; False when TIDAL has no client."""
        client = self._td("td")
        return client is not None and client.is_current(generation) is True

    def _td(self, provider):
        """TIDAL's direct client (built once, on first use; building touches nothing), or None."""
        if provider != "td":
            return None
        if self._tidal is None and self._tidal_dir is not None:
            with self._lock:
                if self._tidal is None:
                    from sources import tidal_direct
                    self._tidal = tidal_direct.TidalDirect(self._tidal_dir)
        return self._tidal

    @staticmethod
    def _setup(provider):
        if provider not in SETUP:
            raise UnknownProvider(str(provider)[:8], "no such provider")
        return SETUP[provider]


def tidal_dir(history_file):
    """TIDAL's private directory for a server whose history file is `history_file` (a path; nothing is created)."""
    return os.path.join(os.path.dirname(os.path.abspath(os.fspath(history_file))), DIRECT_DIR, TIDAL_DIR)


def _deadline(deadline_s):
    return {} if deadline_s is None else {"deadline_s": deadline_s}


def _td_status(status):
    """TIDAL's status for the Blueprint: its unavailable setup errors carry the setup reason. Pending sign-in fields
    (auth_url, oauth_state) pass through for the Blueprint to verify; nothing else is added."""
    status = dict(status) if isinstance(status, dict) else {"state": "unavailable", "error": "status_failed"}
    if status.get("state") == "unavailable":
        error, reason = _TD_ERRORS.get(status.get("error"), ("store_error", ""))
        status["error"] = error
        if reason:
            status["setup_reason"] = reason
    return status
