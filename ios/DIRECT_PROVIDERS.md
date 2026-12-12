# Direct provider connections (native app)

> **Retired (2026-12-12).** The four services below are no longer a Reef source: nothing at runtime imports, lists or calls them. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

How the iPhone app connects the four provider services (Amazon Music `am`, Deezer `dz`, Qobuz `qb`, TIDAL `td`)
through the owner's own Reef server. The retired third-party gateway (`api.zarz.moe`, `reef://session-grant`, `v2grant`)
is gone: the app refuses its pages and links everywhere. Server side: `docs/sources/connections.md` and
`docs/sources/direct_providers.md`.

## What the app does

- **TIDAL** signs in with TIDAL's official OAuth (authorization code + PKCE). The Reef server holds the PKCE verifier,
  exchanges the code and keeps the tokens; the phone only opens the official page and hands the one-time code back to
  the server that started the sign-in.
- **Amazon Music, Deezer, Qobuz** show the setup they still need on the server, in the app's own fixed words: approved
  Amazon Music API access, a Deezer playback agreement, Qobuz-issued app keys. They never offer Connect.
- Nothing about a provider (client IDs, keys, secrets, tokens) is ever entered, stored or shown on the phone. TIDAL's
  client ID is configured on the Reef server with its local setup tool, followed by a server restart.
- A linked TIDAL account is shown as **Account linked** with **Playback unverified**: the server still checks every
  track when it plays. A link is never shown as proof of full audio.
- Whether a source is on stays separate (Reef's web settings). Reading or refreshing the list never connects; only the
  owner's explicit Connect (or Sign In Again) does.

## Wire contract (`/api/connections`)

Every row of a direct server carries `connection_service: "reef-direct-v1"`:

```json
{"key": "td", "state": "connected", "connected": true, "expires_at": "…", "pending_expires_at": "",
 "connection_service": "reef-direct-v1", "authorization": "linked", "playback": "unverified"}
```

- `state`: `connected`, `pending`, `expired`, `unavailable`, `verification_required`, `not_connected`. An unknown
  state, `authorization` or `playback` value makes the row **unavailable** (shown, never acted on).
- `authorization`: `linked` only on a connected TIDAL row, `none` otherwise. `playback`: `unverified` on TIDAL rows.
- `setup` (optional): `{reason, catalog, full_audio, message, hint}`. Only `reason` (`[a-z0-9_]{1,64}`) is used, to
  pick fixed provider text (`client_id_required` for TIDAL: run Reef's TIDAL setup on the server and restart).
  `message` and `hint` are never shown, opened or followed.
- Contradictory rows are unavailable: `linked` on another provider or state, a connected direct TIDAL row that isn't
  linked with unverified playback, setup on a connected row, a TIDAL-only reason on another provider, malformed setup.
- A key listed twice is shown (first row) but never acted on.

Routes: `POST /api/connections/td/connect` (no body) answers `{connection, auth_url, state}` when pending;
`POST …/td/complete` with exactly `{state, code}`; `DELETE …/td/pending` with exactly `{state}`;
`DELETE /api/connections/<key>` disconnects.

## Connect: the status check before any POST

`ReefAPI.startConnection(_:stillCurrent:)` is the only way the app asks a server to start a connection:

1. A fresh `GET /api/connections` (never a cached list).
2. Exactly one row for the provider, marked `reef-direct-v1`, coherent, without setup, able to sign in (only TIDAL).
3. `Task.checkCancellation()` and the caller's `stillCurrent()` (same Connect attempt, server and generation, so a
   Cancel or an A → B → A server change meanwhile sends nothing), then the POST.

An older server (no marker), a missing or repeated row, the marker on another provider's row, setup to do, or an
outdated Connect ends with a fixed message and **zero POSTs**: an old server's Connect would itself contact the
retired gateway. The rows are then read again so the screen shows what the check found.

## Official authorize page

Opened only when it is exactly `https://login.tidal.com/authorize` (https, no port, user, password, fragment or
backslash, that exact path) with exactly these fields, each once, plain names (no percent-encoded names):

| field | value |
| --- | --- |
| `response_type` | `code` |
| `client_id` | `[A-Za-z0-9._~-]{8,128}` |
| `redirect_uri` | `reef://provider-oauth/td` |
| `scope` | `user.read playback` |
| `code_challenge_method` | `S256` |
| `code_challenge` | 43 base64url characters |
| `state` | 43 base64url characters, equal to the pending state |

Unknown, missing or duplicate fields, malformed percent escapes and other providers are refused
(`SessionGrant.verifiedAuthorizePage`). The page opens in an ephemeral `ASWebAuthenticationSession` completing on the
`reef` scheme, so no other app can hand the callback in.

## Callback

Exactly `reef://provider-oauth/td?state=…&code=…` (any order), or TIDAL's error form `error`, `state` and an optional
`error_description`. Printable ASCII only, at most 8192 bytes, no fragment, no other host, path, port or user, no
unknown, duplicate or percent-encoded field names, well-formed escapes; the code is 1–2048 visible ASCII characters
after decoding. `reef://session-grant` and anything from `api.zarz.moe` are always refused (`SessionGrant.parse`).

- The pending sign-in is single-use: checked against its provider, state, expiry, server and generation, then
  consumed **before** the code is sent, only to the server the Connect started on.
- An error callback for the pending state cancels that exact sign-in on its server (`DELETE …/pending`), sends no
  complete, and shows fixed text (declined, or didn't finish), never the provider's description.
- The code is never logged, stored or shown: `Callback` and `Outcome` redact it in descriptions and mirrors, and the
  manual fallback is a `SecureField` cleared on submit, Cancel, error, server change and when Settings closes.

## Playback

The player checks the row before streaming a provider's track (`PlaybackController.checkConnection`): only a row
whose availability is connected streams. An unmarked row, even connected, asks for a server update, so the app never
plays through an older server's gateway session. Setup rows give their fixed setup text. The existing load, selection,
server generation, `wantsToPlay` and command-revision guards are unchanged: a command during the check leaves the row
paused until the listener's own Play.

## Tests

`SessionGrantTests` (authorize and callback vectors, legacy refusal, redaction), `ConnectionAPITests` (the status
check's zero-POST cases, exact bodies, row decoding), `ProviderConnectionsTests` (the round trip, cancels and server
changes during the status check and the sign-in, error callbacks), `PlaybackConnectionBridgeTests` and
`DirectConnectionPlaybackTests` (player gating), `ConnectionSettingsUITests` (fixture UI, light and dark at the largest
text size). All offline: no live TIDAL sign-in, credentials or audio are exercised.
