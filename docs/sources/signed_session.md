# Signed-session host (`sources/signed_session.py`)

> **Retired (2026-12-12).** The signed-session services are no longer a Reef source: nothing at runtime imports, lists or calls them. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

Amazon Music, Deezer, Qobuz and Tidal audio in the Mornye/SpotiFLAC registry goes through one HTTPS gateway
(`https://api.zarz.moe/v2`) that only answers HMAC-signed requests made with a per-install session. The owner
obtains that session once per provider by opening the gateway's verification page (Connect); the page calls back
with a one-time grant that the host exchanges for the session. This module is a narrow Python port of the Mornye
host protocol (MIT, commit `1d7f60f5`; provenance in `docs/sources/provenance/mornye-signed-session/`). It is a
fixed protocol client, not a plugin runtime: no extension JavaScript is loaded or run.

**Status: fixture-only.** Every behaviour below is proven by `tests/test_signed_session.py` against a scripted fake
gateway. No bootstrap, verification, grant exchange or signed request has been made against the real gateway,
and nothing in the app uses this module yet.

## Scopes

One isolated scope per provider; scopes are never merged, even though all four share the gateway namespace.

| key | extension (registry version) | appVersion | allowed signed routes |
|-----|------------------------------|------------|-----------------------|
| `am` | amazon 2.3.14 | `amzn@2.3.12` | `POST /tickets`, `POST /dl/amazeamazeamaze` |
| `dz` | deezer 1.3.7 | `deezer@1.3.5` | `POST /tickets`, `POST /dl/dzr` |
| `qb` | qobuz-web 1.2.23 | `qobuz-web@1.2.21` | `POST /tickets`, `POST /dl/qbz`, `GET /qbz/{track,album,playlist,artist}/get`, `GET /qbz/artist/page`, `GET /qbz/{track,album,artist}/search` |
| `td` | tidal-web 1.2.9 | `tidal-web@1.2.5` | `POST /tickets`, `POST /dl/tid` |

Common manifest values: namespace `zarz-v2`, base URL `https://api.zarz.moe/v2`, platform `extension`, scheme
`ZARZ-HMAC-V1`, header prefix `X-Zarz-`, window 300 s, endpoints `/bootstrap`, `/challenge`, `/session/exchange`,
`/session/refresh`. Each scope's record is `<state_dir>/zarz-v2-<sha256(namespace\nbaseURL\nappVersion\nplatform)[:16]>.json`
(upstream `protocol::filename`), so the four providers have four files.

## Adapter-facing API

```python
from sources.signed_session import default_host, ConnectionRequired, VerificationRequired, GatewayError

host = default_host()                 # lazy; records in Path(config.HISTORY_FILE).parent / "signed_sessions"
host.status("qb")                     # dict, no network, no writes
host.connect("qb")                    # owner clicked Connect: dict, may include auth_url
host.complete("qb", state, grant)     # verification callback: dict
host.clear("qb")                      # dict
host.signed_json("qb", "GET", "/qbz/track/search", query={...})   # decoded JSON
host.signed_json("am", "POST", "/dl/amazeamazeamaze", body={...}, headers={"X-Zarz-Ticket": ticket})
```

`SignedSessionHost(state_dir, *, http=None, clock=time.time_ns, monotonic=time.monotonic, sleep=None, token=secrets.token_hex)`
takes everything it touches by injection, for tests. Importing the module or constructing a host does no disk or
network I/O; the directory is created (0700) by the first operation that writes.

Every operation that may wait takes `cancel=` (a `threading.Event`) and `deadline_s=` (default 30 s, at most
300 s) covering HTTP, single-flight waits and retry sleeps.

### Return values

`status`, `connect`, `complete` and `clear` return the same public shape:

```python
{"provider": "qb", "state": "not_connected" | "pending" | "connected" | "verification_required" | "expired" | "unavailable",
 "connected": bool, "expires_at": "<RFC 3339 or ''>", "pending_expires_at": "<ISO or ''>",
 "app_version": "qobuz-web@1.2.21", "platform": "extension"}   # + "error": "<reason>" when unavailable
```

`connect` adds `"auth_url"` when it returns `pending`: the gateway page the owner opens in a browser. It never
opens anything itself. Session ids, secrets, install ids and grants never appear in any return value, exception
or log line (tested).

### Exceptions (all `SignedSessionError`, with `.provider`, `.reason`, `.to_dict()`)

| exception | when | UI meaning |
|-----------|------|------------|
| `ConnectionRequired` (`not_connected`, `expired`, `invalid`) | no usable session; gateway 401 `SESSION_INVALID`/`bootstrap_session` (session cleared) | offer Connect |
| `VerificationRequired` (subclass of the above) | gateway 428 `VERIFY_REQUIRED`/`verify`; session blocked until Connect | offer Connect |
| `PendingStateError` (`no_pending`, `state_mismatch`, `expired`, `replay`, `malformed`) | callback refused before any network call | show "Connect again" |
| `GatewayError` (`.status .gateway_code .origin .action .retryable .retry_mode .retry_after`) | any other non-2xx; 403 `REQUEST_AUTH_INVALID` | source error |
| `ProviderUnavailable` (subclass) | 503 provider `PROVIDER_UNAVAILABLE` `same_operation` still failing after 2 retries, or Retry-After past the deadline | retry later |
| `RequestRefused` (`route`, `header`, `body`, `query`, `redirect`, `off_host`, `size`) | Reef refused to send or accept | bug / hostile answer |
| `ProtocolError`, `NetworkError`, `DeadlineExceeded`, `Cancelled`, `Superseded`, `StoreError`, `UnknownProvider` | as named; `Superseded` = `clear()` ran while the operation was in flight | |

Upstream response bodies are never returned on errors; only the typed error-contract fields are kept.

## Protocol (as ported)

- **Bootstrap** (`connect` only): `GET <base>/bootstrap?app_version=<v>&install_id=<32 hex>`. The answer is either
  `session_id`/`session_secret`/`expires_at` (stored) or a challenge: `auth_url`/`challenge_url` on the gateway host,
  or a `challenge_id` from which Reef builds `<base>/challenge?cb=<callback>&id=<id>`. The callback is
  `reef://session-grant?cb_version=v2grant&state=<state>`. A state already in the server's URL is adopted (as
  upstream), otherwise Reef's random state is added; either way the `cb` parameter is set to Reef's callback with
  that same state. One network retry on a connection error. Concurrent `connect` calls share one bootstrap; a
  challenge younger than 180 s is handed back again.
- **Callback** (`complete`): checked before any network call — a pending challenge exists for this scope, the state
  matches (constant time), it belongs to the current clear generation and is younger than 10 minutes, and the grant
  is not the last one exchanged. The state is then used up. Exchanges of one scope run one at a time.
- **Exchange**: `POST <base>/session/exchange` with `{"app_version","grant","install_id","platform"}` (compact JSON,
  sorted keys), 429 retried twice (Retry-After clamped 1..300 s, never past the deadline). The answer must carry
  all three session fields with a readable expiry. It is stored only if no `clear()` happened meanwhile and only if
  no different usable session landed meanwhile; a later grant always replaces an earlier one.
- **Signing** (upstream `protocol.rs` `signed_headers`):
  `rolling = base64url_nopad(HMAC-SHA256(secret, "<unix_s // 300>:<session_id>"))`;
  `signature = base64url_nopad(HMAC-SHA256(rolling as UTF-8, "\n".join([scheme, METHOD, path, "", sha256_hex(body),
  timestamp, nonce, session_id, appVersion, platform])))`. The query line is blank on purpose even when the URL
  has a query; `timestamp` is UTC `YYYY-MM-DDTHH:MM:SS.mmmZ`; `nonce` is 24 fresh hex characters per request; the
  body hash covers exactly the bytes sent. Headers: `X-Zarz-{Session,Timestamp,Nonce,Body-SHA256,Signature,App-Version,Platform}`.
- **Refresh**: when the session expires within an hour, `POST <base>/session/refresh` signed, body
  `{"install_id": ...}`, single-flight. Applied only if the stored session is still the one that was refreshed and no
  `clear()` happened; a failed refresh keeps the still-valid session.
- **Signed requests** (`signed_json`): never bootstrap. Errors: 401 `SESSION_INVALID`/`bootstrap_session` clears the
  same session (compare-and-swap) and raises `ConnectionRequired`; 428 `VERIFY_REQUIRED`/`verify` blocks that session's
  generation and raises `VerificationRequired`; either retries once if a different usable session landed while the
  request was out. 403 `REQUEST_AUTH_INVALID` retries once only with a newer session. 503 provider
  `PROVIDER_UNAVAILABLE` retryable `same_operation`: at most 2 retries, delay = Retry-After (seconds or HTTP date)
  else `retry_after_seconds` else 1 s, capped at 120 s and never past the deadline.
- **Transport**: HTTPS to the configured gateway host only (default port, no userinfo, under `/v2/`); no redirects
  (any 3xx is refused); no cookies; connect timeout 5 s, read 15 s, both capped by the deadline; answers capped at
  2 MiB (Content-Length and streamed); `User-Agent: Reef/<appVersion>`; callers may add only `X-Zarz-Ticket`.

## Storage

The records directory must be a real directory (not a symlink) owned by the server user with no group/other
access; each record file must be a regular file (opened `O_NOFOLLOW` relative to the directory fd), owned by us,
mode without group/other bits, at most 64 KiB, and decode to typed string fields (upstream `object_fields` rules:
ASCII case-insensitive keys, `null` = unset, any other type rejected). Otherwise the operation raises `StoreError`
and `status` reports `unavailable`. Writes go to a fresh `O_EXCL` 0600 temp file, `fsync`, rename over the record,
`fsync` of the directory. A record whose namespace/base URL/app version/platform differ from the scope never serves
it. `clear()` removes the session fields and keeps the install id. One `SignedSessionHost` per state directory per
process (`default_host()` is a process singleton); per-scope locks guard every read-modify-write and no lock is held
during HTTP.

## Deviations from the upstream host

- `endpoint()` upstream passes any absolute `https://` path through and caller headers override signed ones;
  Reef allows only the routes above and only `X-Zarz-Ticket`.
- Upstream `signed_fetch` bootstraps automatically on a missing, expired, invalid or blocked session; Reef raises
  `ConnectionRequired`/`VerificationRequired` and bootstraps only from an explicit `connect`.
- Upstream treats a missing or unreadable `expires_at` as non-expiring; Reef treats it as not connected, and
  rejects session answers without a readable expiry.
- The callback is Reef's `reef://session-grant`; upstream's default is `mornye://session-grant`. Reef also sets
  `cb` inside a server-provided verification URL (upstream left it as given) and requires that URL to be on the
  gateway host.
- Callbacks carry an explicit `state` that must match the single pending challenge; a mismatched state does not
  burn the pending one, a matched one is single-use, and a repeat of the last exchanged grant is refused (upstream
  returned success).
- Signed paths are limited to `[A-Za-z0-9_.-]` segments, so the escaped path equals the path as written (the
  escaping helper lives in Mornye's network crate, outside the pinned files). Query strings for the bootstrap,
  challenge and callback URLs follow Go `url.Values.Encode` (keys sorted, `QueryEscape`); that encoder is likewise
  outside the pinned files, and the gateway is not expected to depend on parameter order. Request query strings
  (`signed_json(query=...)`) keep caller order with `%20` escaping, like the extensions' `encodeURIComponent`.
- Secrets cannot be zeroized in Python as upstream does with `zeroize`; they are kept out of every output instead.

## Not done here (later integration)

- Wiring into the app: HTTP endpoints for status/connect/clear, the `reef://session-grant` callback route
  (parse `state` and the grant parameter, whose name the gateway defines and upstream's auth registry handles
  outside the pinned files), server selection binding and endpoint auth, and the native Connect sheet.
- The provider adapters (ticket minting with `resource_hash`, download/stream answers, Deezer decryption) that call
  `signed_json`.
- Live evidence: no real bootstrap, verification, exchange, refresh or signed request has been attempted.
