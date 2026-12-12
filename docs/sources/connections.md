# Service connections API (Amazon Music, Deezer, Qobuz, TIDAL)

> **Retired (2026-12-12).** The four services below are no longer a Reef source: nothing at runtime imports, lists or calls them. `/api/connections` is not registered. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

`connection_api.py` is a Flask Blueprint over the process-wide connection host, `signed_session.default_host()`.
In production that is Reef's own service, `sources/provider_connections.py`
([direct_providers.md](direct_providers.md)); the retired third-party signed gateway (`SignedSessionHost`,
[signed_session.md](signed_session.md)) is kept only as an offline reference and nothing at runtime selects it.

- **TIDAL** links through Reef's direct client ([tidal_direct.md](tidal_direct.md)): the owner's own TIDAL app
  (client id set up on the server by `tools/configure_tidal.py`), TIDAL's official OAuth 2.1 PKCE sign-in in the
  iPhone app, callback `reef://provider-oauth/td`. Until it is set up its row is `unavailable`, setup reason
  `client_id_required`.
- **Amazon Music, Deezer, Qobuz**: Reef has no access, so each row is `unavailable` with a fixed setup reason and
  Connect answers `setup_required`. No page is ever handed out for them.

The app registers the blueprint at start, whatever the four sources' flags say, with its invalidation hook
([signed_integration.md](signed_integration.md)):

```python
app.register_blueprint(connection_api.create_blueprint(invalidate=_invalidate_provider))
```

- `create_blueprint(host=None, invalidate=None)`: `host` defaults to `signed_session.default_host()`, looked up
  on each request, so importing or building the blueprint touches neither the disk nor the network. Tests inject a
  host; there is no setting, flag or environment variable that selects one.
- `invalidate(key)` runs for that one key only after every Disconnect (`host.clear(key)`) and after a Connect or
  Complete whose answer is `connected` (a new TIDAL session). The app wires it to `streamer.invalidate_source(key)`,
  the source's own `clear()` and `invalidate_source(key)` again: the source's monotonic fences drop cached streams
  and every resolve still on its way. It never touches old session records. A failing hook answers the typed 500
  `invalidate_failed` (retryable). TIDAL's files are also bound to the session's generation inside the source, so a
  session that ends without any route (TIDAL refusing a refresh for good) stops them too ([tidal.md](tidal.md)).
- The app-wide cross-site guard (`app.refuse_cross_site`) covers every POST/DELETE here; the blueprint adds no
  guard of its own.

## Rules

- Provider keys are fixed: `am`, `dz`, `qb`, `td`. Any other key is 404 before the host is called. No route takes
  a host, path, method or header from the client (no proxy).
- No query string is accepted on any route (400), so a code can never travel in a URL.
- Bodies: `application/json`, at most 8 KiB, ASCII only, a JSON object with exactly the listed string fields,
  duplicate fields refused. `state` is TIDAL's `oauth_state`: exactly 43 base64url characters
  (`[A-Za-z0-9_-]{43}`); `code` is 1 to 2048 visible ASCII characters (0x21-0x7E). A legacy `{state, grant}` body is
  refused (400) before the host is asked.
- Every answer, errors included, carries `Cache-Control: no-store` (and `Pragma: no-cache`).
- Only TIDAL may answer Connect with a pending sign-in, and only when the host's `auth_url` is exactly TIDAL's
  official authorize URL for that sign-in (`connection_api.verified_auth_url`): `https://login.tidal.com/authorize`,
  no port, user, password, fragment or backslash, and exactly `response_type=code`, `client_id` (8-128
  `[A-Za-z0-9._~-]`), `redirect_uri=reef://provider-oauth/td`, `scope=user.read playback`,
  `code_challenge_method=S256`, a 43-character `code_challenge` and the same 43-character `state`, in the client's
  canonical encoding (so a duplicate, unknown, reordered or percent-encoded field name is refused). Anything else
  pending or carrying an `auth_url`, and any of it for another provider, is 502 `protocol_error`, reason
  `challenge_refused`, with no URL in the answer.
- Answers never contain a token, a code, a PKCE verifier, an account id, a session id or secret, a grant, the
  install id, a signature, a ticket or an exception's text. Logs name the provider and a fixed result word only.
- Reading the list or a row creates nothing and sends nothing: TIDAL's client only reads its own private
  directory (`direct_provider_connections/tidal` next to the history file). Only Complete talks to TIDAL (code
  exchange, account check). The old `signed_sessions/` records are never opened, read as credentials, rewritten or
  deleted, Disconnect included.

## Connection row

```json
{"key": "td", "name": "TIDAL", "state": "connected", "connected": true, "expires_at": "2026-10-23T12:34:56Z",
 "pending_expires_at": "", "connection_service": "reef-direct-v1", "authorization": "linked",
 "playback": "unverified"}
{"key": "qb", "name": "Qobuz", "state": "unavailable", "connected": false, "expires_at": "",
 "pending_expires_at": "", "connection_service": "reef-direct-v1", "authorization": "none",
 "error": "setup_required",
 "setup": {"reason": "partner_keys_required", "catalog": false, "full_audio": false,
           "message": "Qobuz needs partner API keys before Reef can use it", "hint": "..."}}
```

| field | meaning |
| --- | --- |
| `key` | `am` / `dz` / `qb` / `td` |
| `name` | `Amazon Music` / `Deezer` / `Qobuz` / `TIDAL` |
| `state` | `connected`, `pending` (TIDAL only, with its expiry), `verification_required`, `expired`, `not_connected`, `unavailable`. Any other `pending` is `unavailable` with error `challenge_refused`; any other value `unavailable` |
| `connected` | `state == "connected"` |
| `expires_at` | access expiry (RFC 3339) while connected, else `""` |
| `pending_expires_at` | TIDAL's pending sign-in expiry while `pending`, else `""` |
| `connection_service` | always `"reef-direct-v1"`: this server's own direct connections. The iPhone app reads it before it ever POSTs a Connect; a server without it is an older one |
| `authorization` | `"linked"` only for a connected TIDAL row, else `"none"` |
| `playback` | TIDAL's rows only: always `"unverified"`. A linked account is not proof of full audio; every song is checked when it plays |
| `error` | only when `unavailable`: a lowercase code, `setup_required` (or `store_error`, `challenge_refused`, `status_failed`, `status_unavailable`) |
| `setup` | only with `error: setup_required` and a setup reason that is that provider's own: its fixed entry (`reason`, `catalog`: whether search and song details work without a connection, `full_audio`: always `false`, `message`, `hint`). TIDAL: `client_id_required` or `config_invalid`. Never text from a host or a request |

## Routes

| route | body | answer |
| --- | --- | --- |
| `GET /api/connections` | none | `{"connections": [row am, row dz, row qb, row td]}`; one provider's failure is an `unavailable` row, never a failed list |
| `POST /api/connections/<key>/connect` | none or `{}` | TIDAL set up: `{"connection": row pending, "auth_url": "<official>", "state": "<oauth_state>"}` (no network; a second Connect while it is live gets the same one), or `{"connection": row}` when already connected. Not set up, and the other three: 409 `setup_required` |
| `POST /api/connections/<key>/complete` | `{"state", "code"}` | TIDAL: the client exchanges the code and checks the account, then `{"connection": row connected}` after `invalidate(key)`. The other three: 409 `setup_required` (their reason), the host never called |
| `DELETE /api/connections/<key>` | none | `{"connection": row}` after `host.clear(key)` (TIDAL: token file removed, every result in flight dropped; TIDAL's grant itself isn't revoked) then `invalidate(key)` |
| `DELETE /api/connections/<key>/pending` | `{"state"}` | TIDAL: `{"connection": row, "cancelled": true}` when `state` is the pending sign-in (or the completion still exchanging it, which then saves nothing), else `cancelled: false`. The other three: `cancelled: false`, nothing touched |

### Setup required

```json
{"error": "TIDAL isn't set up on this Reef server", "code": "setup_required", "provider": "td",
 "reason": "client_id_required", "status": 0, "retry_after": 0, "retryable": false,
 "hint": "On the Reef server, run tools/configure_tidal.py with your TIDAL app's client ID, ..."}
```

`reason` is the provider's setup reason (`api_access_required`, `playback_contract_unavailable`,
`partner_keys_required`, TIDAL's `client_id_required` / `config_invalid`); `error` and `hint` are that reason's
fixed text, pointing at the server's setup rather than at Connect. Never retryable.

## Errors

```json
{"error": "TIDAL is unavailable", "code": "provider_unavailable", "provider": "td",
 "reason": "rate_limited", "status": 429, "retry_after": 7, "retryable": true,
 "hint": "TIDAL is unavailable right now. Try again in a moment."}
```

`error` and `hint` are fixed text (never an exception's or a provider's); `reason` is a lowercase code
(`[a-z0-9_]{1,64}`, else `""`); `status` is TIDAL's HTTP status when there was one (else 0); `retry_after` is
seconds (0 when unknown). TIDAL's client errors (`tidal_direct.TidalDirectError`) map by their `code`; the
`gateway_error`/`network_error`/`verification_required` codes come only from an injected legacy test host.

| code | HTTP | retryable | when |
| --- | --- | --- | --- |
| `bad_request` | 400 | no | query string, body shape/size/type, malformed state or code, a legacy grant |
| `unknown_provider` | 404 | no | key outside `am/dz/qb/td` |
| `setup_required` | 409 | no | the provider isn't set up / has no access (its setup reason) |
| `pending_state` | 409 | no | callback refused before any network call; reason `no_pending`, `state_mismatch`, `expired`, `replay`, `malformed` |
| `auth_refused` | 409 | no | TIDAL refused the code or the account check (reason e.g. `invalid_grant`): Connect again |
| `connection_required` | 409 | no | no usable session |
| `cancelled`, `superseded` | 409 | `cancelled` yes | the operation was cancelled, or a Disconnect / newer Connect / cancel ran meanwhile |
| `provider_unavailable` | 503 (429 for TIDAL's 429) | yes | TIDAL rate limiting (`rate_limited`), failing (`http_5xx`) or unreachable (`network`) |
| `request_refused`, `protocol_error` | 502 | no | Reef refused to send or follow something (a redirect, a size), or TIDAL's answer isn't the documented shape |
| `deadline_exceeded` | 504 | yes | the operation's deadline passed |
| `store_error` | 500 | no | TIDAL's private directory or file is unsafe or unwritable |
| `invalidate_failed` | 500 | yes | Disconnect / Complete changed the session but `invalidate(key)` raised |
| `internal_error` | 500 | no | anything else (fixed text) |

A song of these four sources that can't play because the provider isn't set up fails to resolve with the
source-bound 409 `connection_required`, reason `setup_required` (TIDAL also `config_invalid`), whose text names the
server's setup step (errors.ProviderFailure), before anything is sent.

## Native client rules

Before any Connect POST, the native client reads `GET /api/connections` afresh and needs the requested provider's
row to carry `connection_service: "reef-direct-v1"`; an older server's row (no marker) gets no POST at all. The rest
of the native contract (official callback handling, setup display) is in ios/DIRECT_PROVIDERS.md.

Every route about one service answers with that service's row. The native client refuses an answer whose
`connection.key` is not the key it asked about (`connect`, `complete`, `DELETE`, `DELETE .../pending`) as
unreadable: it applies no row, keeps no pending verification, opens no page and sends nothing more.

After a Connect, a Disconnect or the owner's Refresh in Settings › Services, the client asks the same server again
for its source list and then for its playback policy (`/api/sources` + `/api/settings`), so the id a track streams
can change without stopping what is playing. Neither runs once the server changed, even if the address came back.

### Playback

The player decides first which id to stream (placeholder match, library copy under `prefer_library`, source off on
the server). Only when that id itself belongs to `am`, `dz`, `qb` or `td` does it read `GET /api/connections` (status
only, it never connects) before loading the stream. A library copy (`nd:…`) of such a track is never gated.

| status read | player |
| --- | --- |
| row `connected` | loads the stream; its automatic retries (1, 2, 4 s) load without reading again |
| `not_connected`, `expired` | fails: "<Name> isn't connected. Connect <Name> in Settings, then try again." |
| `verification_required` | fails: "<Name> asks to verify again. Choose Verify Again for <Name> in Settings, then try again." |
| `pending` | fails: "<Name> is still waiting for its verification. Finish or cancel it in Settings, then try again." |
| `unavailable` | fails: "<Name> isn't available right now. Try again in a moment." |
| 404/405, or no row for the key | fails: the server doesn't offer service connections yet |
| typed error / other error | fails with that error's own text (an ordinary 401 keeps Reef's password text) |

A failed read loads nothing, never streams another service instead, and Play reads again. AVPlayer can't read a
stream's error body, so when such a stream finally fails (after its retries) the player reads the rows once more and
replaces its own message only when the row explains it; nothing is loaded or retried by that read. Either read is
dropped if the listener chose another row, paused, seeked or edited the queue, or the server changed meanwhile (also
A → B → A). A Play while the first read is on its way keeps it; a seek or queue edit leaves the row paused for Play.
