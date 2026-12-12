# TIDAL direct client (`sources/tidal_direct.py`)

> **Retired (2026-12-12).** TIDAL is no longer a Reef source: nothing at runtime imports, lists or calls it. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

Key `td`. Links the owner's own TIDAL account to Reef through TIDAL's documented public OAuth 2.1
authorization-code flow with PKCE (S256), and fetches one track's official MPEG-DASH manifest from the documented
TIDAL API. No third-party gateway, proxy or fallback, no vendor SDK, no device login, no client secret, no
borrowed or internal credentials.

**Status: integrated, fixture-tested.** The default connection service (`sources/provider_connections.ProviderConnections`),
its connection and stream routes, and the Tidal source now use it; native iOS connection work is underway. No
request has been made to TIDAL from Reef, and no app credentials exist yet. Every client behaviour below is proven by
`tests/test_tidal_direct.py` against a fake transport (a real `requests.Session` with a fake adapter mounted) and
private temporary directories; `tests/test_tidal_direct_integration.py` proves the actual service, routes and DASH
materializer offline with synthetic credentials and FFmpeg-made media.

**A linked account is authorization only, not proven playback.** `status()` always reports
`playback: "unverified"`. Whether the owner's app and subscription actually get FULL, unprotected manifests, and
whether their segments play, is unknown until a real account, a registered app and the existing source/media
checks prove it. Nothing here claims full audio.

## Contract (primary sources, checked 2026-10-23)

- Authorization: <https://developer.tidal.com/documentation/api-sdk/api-sdk-authorization>. Authorize
  `https://login.tidal.com/authorize`, token `https://auth.tidal.com/v1/oauth2/token`, PKCE S256.
- API: TIDAL API reference OpenAPI `https://tidal-music.github.io/tidal-api-reference/tidal-api-oas.json`, info
  version 1.10.206 (sha256 `e0a98710bd564360cbe3718afb9af2d9e2c914d03afe40b73af4571a251e8e39`). Server
  `https://openapi.tidal.com/v2`.
  - `GET /users/{id}` with `id=me`: THIRD_PARTY, scope `user.read` (`r_usr` is INTERNAL and never requested).
  - `GET /trackManifests/{id}`: THIRD_PARTY, scope `playback`. Required query `adaptive`, `formats`,
    `manifestType`, `uriScheme`, `usage`. Attributes `trackPresentation` FULL|PREVIEW, `previewReason`,
    `formats`, `uri`, `drmData` ("Absence implies no DRM").
  - `/trackFiles/{id}` is PARTNER tier: never used.
- No revoke endpoint is documented. Disconnect is local only (below).

## Flow

1. **Configure** (owner, once): `write_config(state_dir, client_id)`, or `configure_from_stream(state_dir,
   stream)` for a local CLI that reads the client id from a TTY/stdin (never argv, the environment or chat). The
   TIDAL app must have the exact redirect URI `reef://provider-oauth/td` registered (native handles that URL).
   The configuration is read once per process: **restart Reef after changing it.**
2. **Connect**: `connect()` makes 32 random bytes of `state` (256 bits) and 64 bytes of PKCE verifier (86
   base64url characters), and returns the status plus `auth_url` and `oauth_state`:
   `https://login.tidal.com/authorize?response_type=code&client_id=…&redirect_uri=reef%3A%2F%2Fprovider-oauth%2Ftd&scope=user.read%20playback&code_challenge_method=S256&code_challenge=…&state=…`.
   No network. One pending authorization per server, bound to the clear generation, the Connect attempt, the
   client id, callback and scopes, live for 10 minutes; a second Connect while it is live gets the same one back.
   The verifier stays in server memory only.
3. **Complete**: `complete(state, code)`. Malformed, wrong, replayed (last 32 used states), cancelled, cleared or
   expired states are refused before any network. The pending state is consumed first, then:
   - `POST /v1/oauth2/token` form `grant_type=authorization_code, client_id, code, redirect_uri, code_verifier`
     (body only, nothing in the query, no Authorization header). Never retried.
   - The answer must have `token_type` Bearer (any case), an access and a refresh token (1–8192 visible ASCII),
     an integer `expires_in` of 1 s–30 days, strict JSON (no duplicate keys, NaN or BOM). When `scope` is present
     it must include `user.read` and `playback`; when absent it means the requested scopes (RFC 6749 §5.1).
     Extra fields (TIDAL's token answer carries user details) are ignored, never stored or logged.
   - `GET /v2/users/me` with the new bearer must be a JSON:API `users` resource with an id; only a sha256 of
     the id is kept. Only then is the session saved, and only if no Disconnect, newer Connect or cancel happened
     since.
   - `cancel_pending(state)` with the matching state also cancels a completion already exchanging the code or
     checking the account: it returns `cancelled: true`, the completion raises `Superseded` (no account check
     after a cancelled exchange) and nothing is saved. A wrong or stale state (a newer Connect already
     superseded it, or the completion already landed) returns `cancelled: false` and changes nothing. An
     unusable `token.json` gives the typed `unavailable` status, never an exception.
4. **Use**: `manifest(track_id, quality, expected_s=…)` (below). At most one refresh per call in all: an access
   token within 60 s of expiry is refreshed first (or a concurrent refresh adopted), and then a 401 ends the
   session; otherwise a 401 refreshes once and retries once.
5. **Disconnect**: `clear()` drops the pending authorization, removes the dedicated `token.json` and bumps the
   generation so every result still in flight is dropped. It does **not** revoke the grant at TIDAL (no
   documented endpoint); the owner can remove Reef's app access from their TIDAL account settings.

## Refresh and session end

- `POST /v1/oauth2/token` form `grant_type=refresh_token, refresh_token, client_id, scope` (as the official SDK).
- A missing `refresh_token` keeps the old one; a present one must be valid or the **whole answer is refused**
  and the stored record stays as it was.
- Single-flight per session and access token: concurrent callers share one refresh. No lock is held across the
  network, so `clear()` is never blocked by one.
- A refresh refused with `invalid_grant`, `invalid_client` or `unauthorized_client`, or a 401 on the manifest
  after that call's one refresh (expiry or 401), ends the session for good: `token.json` becomes a tombstone (no tokens, no
  account) and the generation is bumped. Status is `expired` in this process and after a restart until Connect
  succeeds again or Disconnect removes it. 429/5xx/network failures and other refusals keep the session.
- A refresh keeps the same session and generation (same account: no fabricated new session).

## Fences

One in-memory generation counter (clear, a new session, a terminal refusal) and one Connect-attempt counter
(new pending, cancel, clear). Code exchanges, account checks, refreshes and manifests check them after every
network step, after parsing and before saving or returning; a stale one raises `Superseded` and saves nothing.
`manifest()` returns `auth_generation`; `is_current(generation)` (no network, no disk) says whether it still
belongs to the live session, for the integration to check before publishing audio made from it.

## Manifest

`GET /v2/trackManifests/<numeric id>?adaptive=false&formats=FLAC|FLAC_HIRES&manifestType=MPEG_DASH&uriScheme=DATA&usage=PLAYBACK`
(`LOSSLESS` asks for `FLAC`, `HI_RES_LOSSLESS` for `FLAC_HIRES`). The answer must be:

- `data.type == "trackManifests"` and `data.id` the asked track id;
- no `drmData` key at all (present in any form, even null or empty, is `encrypted`);
- `trackPresentation` exactly `FULL` and no `previewReason` key (`preview`);
- `formats` exactly the asked format (`unsupported_format`);
- `uri` a `data:application/dash+xml;base64,` URI of at most 2 MiB, strict base64, UTF-8;
- an MPD that the accepted `sources.tidal.parse_mpd` takes (no DTD/entities, no ContentProtection, one static
  period, one FLAC-in-MP4 audio stream, segment URLs on Tidal's CDN hosts, bounded segments);
- as long as the song: `tidal.full_length(duration, expected_s)` (a ~30 s stream of a longer song is `preview`);
- for `LOSSLESS`, a declared sample rate of at most 48 kHz.

It returns `parse_mpd`'s `{kind: "dash", init, media, duration, sample_rate, timescale}` plus `quality`,
`format`, `presentation: "FULL"`, `drm: False` and `auth_generation`, ready for the existing Tidal DASH
materializer, which still fetches, decodes and probes the real media (depth/rate/length) before anything plays.
The bearer token never goes to the CDN: this client never requests CDN URLs.

403 answers map their documented code (`client_not_entitled`, `concurrent_playback`, `geo_restricted`,
`prerequisite_missing`, `purchase_required`, otherwise `not_entitled`), 404 is `not_found`; error bodies are never
reflected.

## HTTP

Only `POST auth.tidal.com/v1/oauth2/token`, `GET openapi.tidal.com/v2/users/me` and
`GET openapi.tidal.com/v2/trackManifests/<id>`; callers never pass URLs, hosts, methods or headers. Bearer only to
`openapi.tidal.com`; form bodies only to `auth.tidal.com`. `trust_env=False` (no environment proxies, CA bundle or
netrc), no session auth, no default headers, cookies refused and never sent, `Accept-Encoding: identity`.
Redirects are refused, same host or not: a response hook closes any 3xx unread before requests' own redirect
handling (which would read its body). Connect timeout 5 s, read 10 s, both capped by the operation deadline
(default 30 s, at most 300 s, plus an optional cancel event); bodies at most 64 KiB (token/user) or 2 MiB
(manifest), checked against Content-Length and while streaming; every response closed. 429 and 5xx are
`provider_unavailable` (retryable, `Retry-After` seconds up to 3600) and never retried here.

## Private files

`TidalDirect(state_dir)`: a dedicated directory chosen by the integration (not the signed-session directory; its
parent must exist). `config.json` `{version, client_id}` and `token.json`
`{version, client_id, callback, scopes, session, dead, access_token, refresh_token, expires_at_ns, account}`
(tombstone: no token or account fields). A record made for another client id, callback, scope set or version is
not used. Directory 0700 (refused, never repaired, when group/other bits are set or it is a symlink or not ours);
files 0600 regular, one link, ours, at most 32 KiB, read through `O_NOFOLLOW|O_NONBLOCK` descriptors after an
lstat that refuses FIFOs; written through an `O_EXCL` temp file set to exactly 0600 (any umask), fsync, rename,
directory fsync. `status()` never creates or writes anything; nothing is created until configuration or a
completed Connect. The legacy signed-session files are never read, changed or removed.

## Public surface

| Call | Network | Result |
|---|---|---|
| `status()` | no | `{provider, state, connected, authorization, playback, expires_at, pending_expires_at, error?}` |
| `connect(cancel, deadline_s)` | no | status, plus `auth_url` and `oauth_state` while pending |
| `complete(state, code, cancel, deadline_s)` | token + users/me | status |
| `cancel_pending(state)` | no | status + `cancelled` |
| `clear()` | no | status |
| `manifest(track_id, quality, expected_s, cancel, deadline_s)` | refresh? + manifest | info + `auth_generation` |
| `is_current(generation)` | no | bool |

`state` is one of `connected`, `pending`, `expired`, `not_connected`, `unavailable` (with `error`:
`setup_required`, `config_invalid`, `store_dir`, `store_file`, `store_record`, `store_write`). `authorization` is
`linked` only when connected; `playback` is always `unverified`. Errors are `TidalDirectError` subclasses with
fixed text and `provider="td"`, `code`, `reason`, `status`, `retryable`, `retry_after` (`to_dict()`):
`setup_required`, `connection_required` (`not_connected`/`expired`), `pending_state`, `auth_refused`,
`superseded`, `cancelled`, `deadline_exceeded`, `provider_unavailable`, `protocol_error`, `request_refused`,
`store_error`, `stream_refused`.

## Limitations

- No live call has been made; there are no TIDAL app credentials. Real token/user/manifest answers may differ
  from the documented shapes (for example the manifest resource `type`), and this client then refuses rather
  than guesses.
- Segment hosts are checked by the accepted `parse_mpd` (`*.audio.tidal.com`, `*.manifest.tidal.com`); if the
  official API serves segments elsewhere they are refused (`url`) until that is verified and accepted.
- Only non-adaptive FLAC/FLAC_HIRES MPEG-DASH inline manifests are handled; anything else is refused, not
  converted. `HI_RES_LOSSLESS` is a claim until the materializer probes the real depth.
- The bearer token's TIDAL lifetime and the refresh token's lifetime come from TIDAL; Reef keeps no other clock.
- Disconnect does not revoke the provider grant.
