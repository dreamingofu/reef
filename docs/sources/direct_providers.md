# Direct provider connections (Amazon Music, Deezer, Qobuz, TIDAL)

> **Retired (2026-12-12).** These four services are no longer a Reef source: nothing at runtime imports, lists or calls them. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

Reef connects these four services through its own backend only. The third-party signed gateway the first adapters
used (api.zarz.moe, ported from Mornye: [signed_session.md](signed_session.md)) is retired from every production
path: `signed_session.default_host()` returns `sources/provider_connections.py`'s `ProviderConnections`, never a
`SignedSessionHost`, and there is no fallback, setting or flag that brings the gateway back. The old class and its
tests remain as an offline reference for that protocol only. Every public row says so with
`connection_service: "reef-direct-v1"` ([connections.md](connections.md)).

## What production does

- **TIDAL (`td`)**: Reef's direct client, [tidal_direct.md](tidal_direct.md), on its own private directory
  `direct_provider_connections/tidal` next to the history file. The owner sets up a TIDAL app's client id on the
  server (below), links their account through TIDAL's official PKCE sign-in in the iPhone app, and songs play from
  TIDAL's official FULL, unprotected manifests, materialized by the accepted DASH converter ([tidal.md](tidal.md)).
  A linked account says nothing about audio by itself: rows say `authorization: "linked"`, `playback:
  "unverified"`, and each song is checked when it plays.
- **Amazon Music, Deezer, Qobuz**: Reef has no access, so the service is honest about it and holds nothing for them.

| operation | TIDAL | Amazon Music, Deezer, Qobuz |
| --- | --- | --- |
| status (`GET /api/connections`) | its client's state; `unavailable` + setup `client_id_required` until set up | `unavailable`, `error: setup_required`, the provider's fixed `setup` |
| Connect | the official authorize URL + `state` (no network) | 409 `setup_required`, no page |
| Complete `{state, code}` | code exchange + account check, then `connected` | 409 `setup_required`, nothing sent |
| Cancel pending `{state}` | drops the pending sign-in or fences its completion | `cancelled: false` |
| Disconnect | token file removed, generation bumped, caches dropped | the row; caches dropped |
| a song's audio | official FULL manifest only, bound to the session generation | refused before anything is sent: 409 `connection_required`, reason `setup_required` |
| the old signed protocol (`signed_json`) | refused | refused |

Reading a status or a row creates nothing and sends nothing. Old `signed_sessions/` records from the gateway era stay
exactly as they are (never opened, read as credentials, rewritten or deleted). Search and song details of Amazon
Music, Deezer and TIDAL keep using their existing public catalog reads; that is metadata, not playback access.
These four are never matched to another service's audio.

## Setting up TIDAL on the server

1. The owner creates a TIDAL developer app (developer.tidal.com) and registers exactly
   `reef://provider-oauth/td` as its redirect URI, scopes `user.read playback`. A public PKCE client has no
   secret; Reef never asks for one.
2. On the Reef server, as the user Reef runs as: `python3 tools/configure_tidal.py`. It asks for the client ID on
   the terminal (never argv, the environment or a file name; never printed), creates only
   `direct_provider_connections/` (0700) and `tidal/` (0700) where missing, refuses an existing one that isn't a
   private directory of this user (never repairs it, never chmods the history file's directory), and saves
   `config.json` (0600) through the accepted `tidal_direct.write_config`, by a descriptor of the checked directory.
3. Restart Reef (the setup is read once per process), then link TIDAL in the iPhone app's Settings.

`direct_provider_connections/` is Git-ignored and is private runtime state: it is never part of a source archive,
bundle or release artifact; a deployment backup keeps it separately with its 0700/0600 modes.

## Per-provider setup state

Reason codes are fixed in `provider_connections.SETUP` / `SETUP_REASONS`; `full_audio` is `false` for all four
(nothing here proves full audio).

| key | reason | catalog without a connection | what is missing (primary sources checked 2026-10-23) |
| --- | --- | --- | --- |
| `am` | `api_access_required` | yes | The Amazon Music Web API is a closed beta for approved developers; it uses Login with Amazon with a security profile and API key. Public catalog pages confer no playback. developer.amazon.com/docs/music/API_web_overview.html, API_web_LWA.html, API_playback_sessions.html |
| `dz` | `playback_contract_unavailable` | yes | Deezer's public API is catalog metadata; no full-track playback contract for third-party apps is established. A metadata token or public search is not full-audio access. developers.deezer.com |
| `qb` | `partner_keys_required` | no (Qobuz search is a signed call) | Qobuz requires a provider-issued app ID and app secret, available through its API partnership program. static.qobuz.com/apps/api/QobuzAPI-TermsofUse.pdf |
| `td` | `client_id_required` (`config_invalid` when the saved one is unusable) | yes | The owner's TIDAL app client id on this server (above). After that, whether the owner's app and subscription actually get FULL manifests is decided per song by TIDAL; previews and DRM are refused. developer.tidal.com/documentation/api-sdk/api-sdk-authorization; tidal-music.github.io/tidal-api-reference |

## Not done

- No live TIDAL call, sign-in or playback has been made: there are no app credentials yet. Everything above is
  proven against fake TIDAL hosts and FFmpeg-made media (tests/test_tidal_direct_integration.py), not live audio.
- Amazon Music, Deezer and Qobuz stay at their setup state until the provider grants access (approved Amazon
  developer access, Qobuz-issued keys, a Deezer playback contract). Nothing is borrowed or reverse-engineered.
- The web app shows the four services' states read-only (Settings › Sources › Services); linking TIDAL happens in
  the iPhone app, which handles the `reef://provider-oauth/td` callback.
- Disconnect does not revoke TIDAL's grant (no documented endpoint); the owner can remove Reef's access in their
  TIDAL account.
