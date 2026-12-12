# Signed-session sources in Reef (Amazon Music, Deezer, Qobuz, Tidal)

> **Retired (2026-12-12).** The signed-session services are no longer a Reef source: nothing at runtime imports, lists or calls them. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

How the four signed-gateway adapters ([amazon.md](amazon.md), [deezer.md](deezer.md), [qobuz.md](qobuz.md),
[tidal.md](tidal.md)) are wired into the server: registry and flags, the connections Blueprint
([connections.md](connections.md)), typed failures, direct CDN files, materialized files and the fences that keep a
disconnect, a new session or a switch-off from letting anything old play. Tests: `tests/test_signed_integration.py`
(actual adapters on fake hosts/sessions, the real app and streamer, real FLAC/CENC/Blowfish/DASH media).

## Registry and flags

- `sources.ALL` lists 14 implemented sources: `yt mc nd js sc sp ap bg ml gn` unchanged, then `am dz qb td`.
  `sources.SIGNED` maps those four keys to (adapter, its error class); `sources.SIGNED_FLAGS` maps their settings.
- Flags (Settings bool, env counterpart, default off, a restart registers): `amazon_music` / `REEF_AMAZON_MUSIC`,
  `deezer` / `REEF_DEEZER`, `qobuz_web` / `REEF_QOBUZ_WEB`, `tidal_web` / `REEF_TIDAL_WEB`. `default_source` lists
  all 14 keys; one that is off falls back to YouTube.
- `/api/sources` describes them as `can_keep: false`, `playback: "direct"`, `requires_connection: true`,
  `catalog_only: false`. `/api/download` refuses them (`can_keep`).
- Turning one of the four flags on or off in Settings (PATCH /api/settings) invalidates that provider at once (below):
  its source answers `off` and nothing cached plays, even before the restart that unregisters it.
- Pasted links: `/api/link` keeps its YouTube-only parser. A pasted Amazon/Deezer/Qobuz/Tidal URL is not claimed;
  search those sources (or play their ids) instead.
- Never connected automatically: only POST `/api/connections/<key>/connect` bootstraps. Playing, searching,
  prefetching and the status list never call `connect`.

## Connections Blueprint and invalidation

`app.register_blueprint(connection_api.create_blueprint(invalidate=_invalidate_provider))` at start, whatever the
flags. The app's own `require_password` (Tailscale/loopback or Reef's password, its 401 unchanged) and
`refuse_cross_site` hooks run before its views; it answers `no-store` itself. GET `/api/connections` reads only the
host's local records, all four rows, also while the sources are off.

`_invalidate_provider(key)` runs after a Disconnect, after a Connect/Complete that ends `connected`, and after a flag
change: `streamer.invalidate_source(key)`, then the adapter's `clear()` (metadata, searches, its store of materialized
files, in-flight work aborted), then `invalidate_source(key)` again so nothing the old state let through lands in
between. The host's session is never touched; other providers are never touched.

`streamer.invalidate_source(key)` bumps `_src_gen[key]` (only ever counts up: no ABA), marks that source's cached
entries dead, drops its in-flight markers and its tracks' histories (what was last served, the `?fresh=` tokens acted
on: also of ids no longer cached or in flight) and bumps their per-id generations, so a new session starts from none
of the old one's state. A signed entry is stored with the generation its extraction started under (`sgen`) and is
refused by `_usable`, `_checker` (every upstream open, every reopened piece), `_current` (direct CDN bodies, below),
the file body and `info()` once the generation moved. An extraction that the generation or a
switch-off overtook raises a `superseded` failure: it is never cached and never returned, not even by the
stale-retry/prefetch fallback (which keeps its old behaviour for every other source).

## Typed failures

`sources.failure(key, e)` binds an exception to provider `key` only when `key` is the signed source the boundary
itself called (the `src` of /api/search, the parsed id of /api/stream): that adapter's own error class keeps its
typed fields; anything else it raised (or a streamer refusal of its answer) becomes `source_unavailable` /
`internal` without the exception's text. Never from a request's or an exception's provider text.

`errors.ProviderFailure` answers `{error, block, hint, code, provider, reason, status, retry_after, retry_mode,
retryable}` (the iPhone app's `ProviderFailure` decoder reads `provider` first), `Cache-Control: no-store`:

| code / case | HTTP | block |
|---|---|---|
| `connection_required`, `verification_required` | 409 | `CONNECTION_REQUIRED` (final: no reload) |
| reason `superseded` / `cancelled` (a disconnect, clear or switch-off overtook the work) | 409 | `UNKNOWN` |
| gateway/CDN 429 | 429 | `RATE_LIMITED` |
| 503 / `provider_unavailable` | 503 | `UNKNOWN` |
| reason `deadline` | 504 | `NETWORK` |
| reason `network`/`network_error`/`timeout` | 502 | `NETWORK` |
| `stream_refused` with `not_found`/`not_streamable`/`track_unavailable`/`preview` | 502 | `GONE` |
| everything else (`stream_refused`, `dependency_missing`, `source_unavailable`) | 502 | `UNKNOWN` |

The block comes from the typed fields, never from the text, so no gateway wording can become YouTube's GONE or
LOGIN_REQUIRED. Never 401 (that is Reef's password). The message is the adapter's own fixed text only when it is
short and carries no URL, path or long hex; otherwise a fixed per-code sentence. The web page shows a provider
failure's own message and hint (`errorInfo`), and the player treats `CONNECTION_REQUIRED` as final.

`/api/stream/<id>/info` stays cache-only: it never resolves; a signed source's entry says nothing (`stream: null`)
once its generation moved or the source is off.

## Direct CDN files

Each adapter has `media_url(url, base=None, playlist=False)`: `url` (resolved against `base` for a redirect) when it
passes that adapter's own CDN rule, else None; always None for a playlist and while off.

| source | allowed hosts |
|---|---|
| Qobuz | exactly `streaming-qobuz-std.akamaized.net` |
| Tidal | subdomains of `audio.tidal.com`, `manifest.tidal.com` |
| Deezer | subdomains of `dzcdn.net`, never a `preview` host |
| Amazon Music | subdomains of `cloudfront.net` (its songs only ever play as files: `usable()` refuses anything else) |

The streamer's checked pool asks the entry URL and every redirect Location only after the hook accepted it (at most
3 hops), on a session that keeps no cookies and has `trust_env = False` (no `.netrc`, environment proxy or CA
override; SoundCloud shares it). Only `User-Agent` (and the player's `Range`) is sent; gateway headers never leave
the host. `progressive` accepts `audio/flac`→`flac` besides MP3/AAC; SoundCloud's HLS path is unchanged. Before an
entry of a signed source is cached it must also pass the source's own `usable()` (Qobuz: URL not about to expire).

A signed source's direct body is fenced on its connection (`_current`: entry not dropped, source registered and on,
generation unchanged), since a request or read can block for a while: checked before each redirect hop is asked,
after every upstream open returns (the opened response is closed and the request answers the typed `superseded`
409), immediately before the answer's headers, before every upstream read and again on what each read brought before
it is yielded. Once headers are sent the status can't change: a disconnect, a new session or a switch-off (also off
and on again) just ends the body, without another byte. Its upstream response is closed exactly once on every path:
body end, partial read, refusal, a HEAD, and a response closed before its first chunk (the WSGI iterable's own
`close()`). Every other source's transport (YouTube, Monochrome, Navidrome, JioSaavn, catalogs, SoundCloud and its
HLS) is unchanged.

## Quality fields

`_checked_entry` keeps `codec`, `sample_rate` (int 8000..768000), `bit_depth` (8/16/24/32), `channels` (1..8),
`duration` (finite, (0, 48 h]), `bitrate`: each optional and left unknown when absent, but a present malformed value
(bool, float, string, huge, non-finite) refuses the entry, and `codec: flac` must go with `audio/flac`. Song info
shows `bit_depth`, `channels` and a quality label made only from those checked values (`FLAC 24-bit/96 kHz`), never
from a catalog's best tier; for a file, `size` is its byte count. No path, hash or materialization id is shown.

## Materialized files

A `protocol: "file"` entry is accepted only from a signed source, without any URL, when its `materialized.source` is
that very source, its path is absolute and canonical, `bytes` a real int and `sha256` 64 hex, and the source's own
`usable(native_id, entry)` holds (`gateway_audio.file_entry_ok`: that source's private store still holds that path
for that id under that publish tag, same inode and size). Its (device, inode) is recorded. Nothing from a request or
a remote answer can name a path.

Every request (`_serve_file`, no HTTP loopback, no FFmpeg):

1. The entry must be current: not dead, its source registered and on, its generation unchanged, `usable` true, and
   the store directory private (owned, no group/other bits).
2. `os.open(path, O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)`; `fstat` must be a regular file we own with no
   group/other bits, the recorded (device, inode) and the entry's size.
3. On every request, before anything is answered, that very descriptor's bytes are read (1 MiB `pread`s, currency
   checked before and during) and must hash to the entry's SHA-256; nothing is remembered between requests, so a
   file changed in place (even same inode, size and timestamps) is refused and rebuilt. The `fstat` identity is
   checked again after hashing, and currency once more. Hashing never fetches or converts the song again.
4. Range: none → 200; `bytes=a-b` / `a-` / `-n` → 206 with exact `Content-Range`/`Content-Length`; a start past the
   end (or `-0`) → 416 `bytes */size`; a multi-range or garbage → 200 whole. `Accept-Ranges: bytes`,
   `Cache-Control: no-store`, `Content-Type: audio/flac`.
5. The body reads 64 KiB with `pread` and checks currency before every read and again before yielding it: a clear,
   switch-off or eviction mid-body emits nothing more. After headers the status can't change; the body just ends.
6. The descriptor is closed exactly once on every path: body end, response close (also never-iterated responses,
   via `call_on_close`), a 416, or any failure before the response.

A file that is gone or changed drops the entry and resolves once more (a mid-song Range continues only on a
byte-identical rebuild: same SHA-256 and size, `_ident`), else 502 `EXPIRED` so the player reloads; a disconnect or
switch-off instead answers the typed `superseded`. A file entry lives in the cache as long as its source keeps the
file (6 h store TTL, store caps evict sooner), so a long or paused song doesn't fetch and convert it again.

## Prefetch

Search, search-all and Home never warm a signed source's song (its resolve asks the gateway for a ticket and may fetch
and convert the whole song). The player's explicit POST `/api/prefetch` (next up, at most 5 ids, the existing
2-worker pool) may, on the existing session only.

## Rollout notes

Install a compatible iPhone app before switching a flag on; switching on takes a backend restart. Amazon Music,
Deezer (decryption check) and Tidal (DASH) need `ffmpeg`/`ffprobe` on the server; Deezer needs `pycryptodomex`.
Live gates remain the owner's: a real Connect per provider, real gateway answers, CDN hosts and lifetimes, and
AVPlayer playback of the served FLAC.
