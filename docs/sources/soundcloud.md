# SoundCloud source (`sc`)

`sources/soundcloud.py` searches SoundCloud and resolves a track to its full-length stream on SoundCloud's own
CDN. It is registered in `sources.ALL` (after JioSaavn) but **off by default**: the `soundcloud` setting
(`REEF_SOUNDCLOUD=0`, also in Settings) must be on, and like every source it registers at start, so turning it on
takes a restart. While off, `enabled()` is False, `search`/`resolve` refuse without touching the network, `/api/sources`
doesn't list `sc` (an older app never sees the new id) and `/api/stream/sc:…` is a 404. Switching it off in Settings
also `clear()`s its client_id and remembered tracks. `can_keep` is False. `/api/sources` describes it as
`{"key": "sc", "name": "SoundCloud", "can_keep": false, "codec_label": "AAC", "catalog_only": false,
"playback": "direct", "default": …}` (a track's own `codec`, aac or mp3, wins); the native app already knows the key.
Track art (`i1.sndcdn.com`, the only art host seen) is in `/api/thumb`'s exact host list, fetched without redirects.

## Provenance

The adapter follows the api-v2 contract used by the Mornye/SpotiFLAC **SoundCloud extension 1.0.11** listed in the
Mornye registry (`sources/provenance/mornye-registry.json`, entry `soundcloud`): package
`https://raw.githubusercontent.com/zarzet/SpotiFLAC-Extension/main/extensions/soundcloud.sflx`, sha256
`0780c6af41a3b3a082ace9c84d83aef3ab5ca81f15bfcce8e8a5cdc2235eabee` (checked against the downloaded archive on
2026-10-22; its `index.js` sha256 `62b99cc7febb9c8b096adce38e1158342c1c438f24c550ec3ab9a78c8ac6492f`, manifest
`21dce8a0cf44274e7e4dc734384999f51f9217df33c090e03e80b14b4dd14417`). The registry repository is Apache License 2.0
(`sources/provenance/LICENSE`, `NOTICE`). The extension's JavaScript was read as data and never run; no code was
copied. What was taken from it is the contract: client_id discovery from the soundcloud.com page / a-v2.sndcdn.com
bundles, the `search/tracks` and `tracks/<id>` calls, and asking a transcoding URL with `client_id` +
`track_authorization` for `{"url": ...}`. Validation, ranking, HLS handling and caching are Reef's own.

## Contract (observed 2026-10-22, public endpoints, no account, no cookies)

| step | request | answer |
| --- | --- | --- |
| client_id | `GET https://soundcloud.com/` (75 KB) then the last ≤ 8 `https://a-v2.sndcdn.com/assets/*.js` | `client_id:"<32 alnum>"` in `55-*.js` |
| search | `GET https://api-v2.soundcloud.com/search/tracks?q=&limit=&offset=0&access=playable&client_id=` | `{collection: [track]}` |
| track | `GET https://api-v2.soundcloud.com/tracks/<id>?client_id=` | track (cold info / art / fresh `track_authorization`) |
| stream | `GET <transcoding.url>?client_id=&track_authorization=` (`/media/soundcloud:tracks:<id>/<uuid>/stream/{hls,progressive}`) | `{"url": <signed CDN URL>}` |

A track's `media.transcodings` seen in a five-query survey (`evidence/survey.json`):

- `aac_160k`, `aac_96k` — `hls`, `audio/mp4; codecs="mp4a.40.2"`: the common case. The media playlist (served as
  `application/vnd.apple.mpegurl`, CORS `*`) is `#EXT-X-VERSION:7`, `TARGETDURATION:10`, `PLAYLIST-TYPE:VOD`,
  one `#EXT-X-MAP` (`init.mp4`, 833 B, `ftyp`+`moov` with `mp4a`/`esds`), ~10 s `dataNNN.m4s` fMP4 segments
  (`styp`/`sidx`/`moof`/`mdat`), `#EXT-X-ENDLIST`. Every URI is absolute https on
  `playback.media-streaming.soundcloud.cloud` (CloudFront, S3 origin). Track 242136202: 24 segments summing to
  235.018 s for `duration` 235017 ms / `full_duration` 235019 ms.
- `abr_sq` — `hls`, `audio/mpegurl` (an adaptive master): its stream request answered 404 publicly.
- `mp3_0_0` / `mp3_0_1` / `mp3_1_0` — `progressive` (and an `hls` twin), `audio/mpeg`: older uploads. One whole
  file on `cf-media.sndcdn.com` (track 312132953: `bytes 0-65535/1946852`, 128 kbps × 121.689 s, MPEG frame sync
  `fffb9064`, Server AmazonS3).
- `cbc-encrypted-hls` / `ctr-encrypted-hls` — DRM (major-label catalogue, e.g. track 1367286193). Refused.
- `policy: SNIP` tracks carry only `snipped: true` 30 s transcodings with `duration` 30000 vs `full_duration`
  194638. Refused.

Signed URLs (CloudFront `Policy`/`Signature`/`Key-Pair-Id`, plus `expires` on HLS): the playlist URL ~6 min, its
segment/init URLs ~2 h 4 min, a progressive file ~4 min from issue (`evidence/signed-url-shape.json`).

## Rules the adapter enforces

- **Full tracks only.** Policy must be `ALLOW`/`MONETIZE` (or absent); `streamable` not false; `access`, when
  present, `playable`; `state`, when present, `finished`; `duration` within max(3 s, 2 %) of `full_duration`.
  A transcoding is skipped when `snipped` isn't false/absent, its preset says preview/snip, its own `duration`
  differs from the track's, its protocol is encrypted, its codec is Opus/unknown, or its URL isn't exactly
  `https://api-v2.soundcloud.com/media/soundcloud:tracks:<this id>/<uuid>/stream/<its protocol>`.
- **Ranking.** AAC before MP3 (iOS-native); a whole progressive file before HLS of the same codec; then bitrate;
  an `abr` master last. At most 4 candidates are tried.
- **Hosts, checked before every request and every redirect hop (≤ 3):** api `api-v2.soundcloud.com`, page
  `soundcloud.com`, bundles `a-v2.sndcdn.com`, progressive `cf-media.sndcdn.com`, HLS playlists/segments/keys
  `cf-hls-media.sndcdn.com` or a proper subdomain of `media-streaming.soundcloud.cloud`, art `iN.sndcdn.com`.
  https only, port 443 or none, no userinfo, no fragment, no quote/space/control characters. Cookies are refused
  by the session's cookie policy.
- **Bounds.** Connect 4 s / read 10 s and 20 s per body; one retry on a dropped connection, timeout or 5xx; api
  bodies ≤ 2 MB, page ≤ 2 MB, bundles ≤ 8 MB, playlists ≤ 2 MB, ≤ 8000 segments, ≤ 12 h, master nesting ≤ 3.
- **Auth refresh, once.** api-v2 401/403 drops the client_id and retries once. A stream request 401/403 drops the
  client_id *and* re-fetches the track (new `track_authorization`) once; a second refusal fails.
- **Caches.** client_id 6 h (a failed discovery isn't retried for 60 s); tracks 5 min (≤ 500). `forget(id)` and
  `clear()` bump an epoch: an answer fetched before them is returned to its caller but never remembered, so a slow
  pre-forget lookup can't restore a dropped track or client_id. Single-flight client_id discovery.
- **No other provider.** A track with no playable full stream raises `Unavailable`; nothing searches elsewhere.

### HLS validation (`normalize_media_playlist`, `master_choice`, `load_hls`)

Master playlists: an `#EXT-X-MEDIA:TYPE=AUDIO` rendition with a URI (DEFAULT=YES, else the first) wins; else the
highest-BANDWIDTH `#EXT-X-STREAM-INF` whose `CODECS` are all `mp4a.*` and that has no `RESOLUTION`. A
`#EXT-X-SESSION-KEY` other than `METHOD=NONE`, `#EXT-X-DEFINE`, or a choice off the CDN is refused.

Media playlists must start `#EXTM3U`, end with `#EXT-X-ENDLIST` (nothing after it), have `#EXT-X-TARGETDURATION`
not exceeded by any `#EXTINF` (0 < d ≤ 120), each URI preceded by exactly one `#EXTINF`, and EXTINF total within
max(3 s, 2 %) of the track. Rewritten on the way out: every segment / `#EXT-X-MAP` / key URI made absolute and
host-checked; `#EXT-X-BYTERANGE` and MAP `BYTERANGE` made explicit `n@o` (an offset-less range must continue the
same resource); segment titles and `#` comments dropped. Kept as is: VERSION, TARGETDURATION, MEDIA-SEQUENCE,
DISCONTINUITY(-SEQUENCE), PLAYLIST-TYPE (VOD/EVENT only), INDEPENDENT-SEGMENTS, PROGRAM-DATE-TIME, START, BITRATE,
and any other `#EXT` tag without a `URI=` attribute. Encryption: `METHOD=NONE`, or `AES-128` with an https key on
the HLS hosts, optional 128-bit hex `IV`, `KEYFORMAT` identity only; `SAMPLE-AES`, `SAMPLE-AES-CTR`, FairPlay
(`com.apple.streamingkeydelivery`) and anything else are refused. Refused tags: LL-HLS (`PART`, `PRELOAD-HINT`,
`RENDITION-REPORT`, `SKIP`, `SERVER-CONTROL`), `GAP`, `DEFINE`, `CONTENT-STEERING`, `DATERANGE` (interstitials),
`I-FRAMES-ONLY`, master-only tags, and any unknown tag carrying `URI=`.

## Resolve entries (contract for the streamer integration)

Progressive (works with today's streamer):

```python
{"url": "https://cf-media.sndcdn.com/....128.mp3?Policy=...", "headers": {"User-Agent": ...}, "mime": "audio/mpeg",
 "ext": "mp3", "duration": 121.689, "codec": "mp3", "bitrate": 128, "protocol": "progressive", "expire": 1792722145}
```

The file is probed with `Range: bytes=0-0` first: 206, matching Content-Type, `Content-Range` total ≥ 8000 B/s ×
duration. Its signature lasts ~4 min, so a later Range can 403: today's streamer then re-resolves (`forget` → new
track_authorization → new URL of the same file).

HLS (needs the integration):

```python
{"url": "<media playlist URL>", "headers": {...}, "mime": "application/vnd.apple.mpegurl", "ext": "m3u8",
 "protocol": "hls", "hls_manifest": b"#EXTM3U\n...", "duration": 235.018, "codec": "aac", "bitrate": 160,
 "segments": 24, "encrypted": False, "expire": 1792729337}
```

## Streamer integration

SoundCloud is a *checked* source: it has a media URL check (`Source.media_url`, default None for the other sources,
which keep requests' own redirect handling). `SoundCloud.media_url(url, base=None, playlist=False)` accepts a
progressive file on `cf-media.sndcdn.com`, or with `playlist` an HLS URI on the HLS CDN hosts, through `checked_url`,
and nothing while the source is off.

- **`streamer._extract`** (`_checked_entry`) keeps only checked fields: `protocol` (`hls` | `progressive`), `url`
  (passes the check unchanged), `headers` (User-Agent / Accept / Accept-Language / Referer / Origin only, plain
  strings), `mime`+`ext` (`audio/mpeg`→`mp3`, `audio/mp4`→`m4a`, `application/vnd.apple.mpegurl`→`m3u8`),
  `duration` (finite, 0 < d ≤ 48 h), `expire` (the source's own, finite epoch seconds; required for HLS, never taken
  from a URL parameter), `codec`, `bitrate` and, for HLS, `hls_manifest` (bytes ≤ 2 MB, UTF-8, `#EXTM3U` first, one
  `#EXT-X-ENDLIST` last, every segment line and every `URI="…"` absolute and passing the playlist check unchanged).
  Bools, NaN/inf, huge ints, strings for numbers and unknown headers (Cookie, Authorization, Range…) are refused;
  nothing malformed is cached. The entry remembers which registered source checks it (`checked`), never a callable.
- **HLS**: `/api/stream/sc:<id>` answers `entry["hls_manifest"]` as is: 200, `application/vnd.apple.mpegurl`,
  `Cache-Control: no-store`, exact `Content-Length`, `Accept-Ranges: none`. A Range header is ignored (always the
  whole playlist, never a 206). Nothing is fetched upstream for it; AVPlayer fetches the absolute CDN segment URLs
  itself (no segment proxy, no ffmpeg, never saved as a file).
- **Progressive**: the existing Range/piece proxy, on a separate cookie-less pool (`streamer._checked_session`). The
  URL and every redirect's `Location` (resolved against the current URL) pass the check *before* they are asked; at
  most 3 redirects; Authorization / Cookie headers are dropped if a hop changes host. A refused URL or hop is a 502
  `UNKNOWN`, a failed request a 502 `NETWORK`; neither message carries the signed URL.
- **Gates**: the cache's generations, `?fresh=`, prefetch and `_clear_cache` work as for every source. An entry is
  reused only while `SoundCloud.usable` says so (on, canonical id, `lasts`), and every open / resume and every
  playlist answer checks again that the source is on, so an entry resolved before a switch-off is never served.
- **Same file**: entries without itag/lmt/clen are identified by (protocol, URL path) (the query is only the
  signature), so a mid-song Range or a resumed body only moves to a re-resolved URL of the same file; a different file
  or a switch to HLS gets the existing 502 `EXPIRED` (reload) and a resumed body stops instead of splicing.

Keep stays off (`can_keep = False`) until a keep path for HLS exists.

## Evidence and limits

Evidence (bounded: metadata, playlists, ≤ 64 KB of a first segment / file; signed queries and the client_id
redacted): `~/.local/share/reef-native-ios/evidence/20261022-soundcloud/` — `search-*.json`, `track-*-streams.json`,
`survey.json`, `signed-url-shape.json`, `live-source-smoke.json`, `*-http.json` (status, timing, CDN headers).

- No iPhone/AVPlayer playback has been tried; the streamer integration is checked offline only (fixture source →
  streamer → Flask `/api/stream`, `tests/test_soundcloud_stream.py`). A web browser without native HLS can't play
  the playlist through `<audio>`.
- Short progressive signatures (~4 min): the streamer reuses a cached entry only while its signature outlives the
  track + 60 s (the rule every source follows), so for an MP3 longer than ~3 min (and a shorter one once its
  signature has aged) a later Range request resolves a fresh
  signature of the same file (one api-v2 stream call and a probe) instead of reusing the cache; a 403 mid-body
  re-resolves the same way. That is slower than a cache hit, not a failure; prefetching such a track saves little.
- DRM-only tracks (much of the major-label catalogue) and SNIP previews have no stream here, by design.
- Segment signatures last ~2 h: a track much longer than that can't finish on one playlist (`usable` is False
  for it; such tracks need a re-resolve mid-play, which the player would have to do).
- client_id discovery scrapes soundcloud.com; if SoundCloud moves it, discovery fails (60 s back-off) until the
  pattern is updated. Public api-v2 is undocumented and may change or rate-limit (429 → `Unavailable`).
