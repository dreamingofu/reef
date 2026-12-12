# Qobuz source (`qb`): provenance and behaviour

> **Retired (2026-12-12).** Qobuz is no longer a Reef source: nothing at runtime imports, lists or calls it. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

`sources/qobuz.py` is a native Python port of the parts of the **qobuz-web** extension that Reef's `Source`
interface needs: song search, one song's tags and cover art, and the song's own full-length FLAC. No upstream
JavaScript is run or shipped.

## Provenance

- Upstream: qobuz-web **1.2.23** (manifest `version`), homepage <https://github.com/zarzet/SpotiFLAC-Mobile>,
  package `https://raw.githubusercontent.com/zarzet/SpotiFLAC-Extension/main/extensions/qobuz-web.sflx`, SHA-256
  `dcea18590c4d64d1d236469a22d879e417ada61313b548c4297a406a817351e2` (matches the registry entry; 26 753 bytes,
  `manifest.json` + `index.js`; checked by the Reef root before porting).
- Listed by the Mornye extension registry (`sources/provenance/mornye-registry.json`, version 1, updated
  2026-10-22, SHA-256 `a2061681559c2e9346c78db79b6c1675402130cb3bccfb1832fddbc948a5207e`), from
  github.com/mornyeapp/Mornye-Extension (Apache-2.0; its `LICENSE` and `NOTICE` are already vendored in
  `sources/provenance/`). The package carries no LICENSE or NOTICE of its own; attribution is kept here and in the
  module docstring.
- Signed session: the manifest's `signedSession` block pins `appVersion` **`qobuz-web@1.2.21`** while the package
  version is 1.2.23. That difference is upstream's and intentional: the gateway scope is keyed on the signed-session
  app version, so Reef's host (`sources/signed_session.py`, scope `qb`) signs as `qobuz-web@1.2.21`, exactly as the
  manifest says, with namespace `zarz-v2`, base URL `https://api.zarz.moe/v2`, platform `extension`.
- Taken from upstream (facts, re-implemented in Python):
  - `getMetadataJSON` / `metadataURL`: signed `GET /qbz/track/search?query&limit&offset=0&app_id=798273057` and
    `GET /qbz/track/get?track_id&app_id=798273057` (`appId` default 798273057); `metadataCollectionItems` (the
    `tracks` list or `tracks.items`).
  - `formatTrack` fields: `trackDisplayTitle` / `albumDisplayTitle` (title plus " (version)"), `trackArtistName`
    (performer, `artists`, main/featured artists of the `performers` credits, album artist last), `duration`
    (seconds), `isrc`, `parental_warning`, `album.image.{large,small,thumbnail}` with `upscaleImageURL`
    (`_<n>.jpg` -> `_max.jpg`), `qobuzAudioQualityLabel` (catalog maximum, metadata only).
  - `signedTicket`: `POST /tickets {"capability": "download_ticket", "provider": "qbz", "resource_hash"}` with
    `resource_hash = sha256("qbz:track:" + lower(id))`, `ticket_id` or `ticket` in the answer.
  - `fetchProviderDownloadInfo`: the ticket is minted for the **full** `https://open.qobuz.com/track/<id>` URL,
    because the gateway's `/v2/dl/qbz` derives the hash from `body.url || body.id` at consume time (a bare-id
    ticket fails with "Ticket resource mismatch"); then `POST /dl/qbz {"quality", "upload_to_r2": false, "id",
    "type": "track", "url": <same full URL>}` with `X-Zarz-Ticket`. `retry_mode` `poll_existing` keeps the ticket,
    every other retry mints a new one.
  - `mapMusicDLQuality` (6 -> `cd`, 7 -> `hi-res`, 27 -> `hi-res-max`) and `qualityFallbackChain`
    (27 -> 27, 7, 6; 7 -> 7, 6; 6 -> 6).
  - `parseDownloadInfo`: `error` / `detail` / `success: false` are failures; the URL is `download_url`, `url` or
    `link`, top level or under `data`; `bit_depth`; `sampling_rate` (kHz when below 1000).
  - `validateDownloadedDuration`: a file more than 10 s shorter than the catalog length is a preview or truncated.
- Not ported: the public `www.qobuz.com` / widget metadata fallback, the store-page HTML search, `qobuzPreviewURL`
  (its app secret and `getFileUrl` previews), albums, artists, playlists, URL handling, genres, credits, lyrics,
  ISRC library checks, file downloads and tagging, the in-extension metadata retries.

## Behaviour

- Off by default: the `qobuz_web` setting does not exist yet, so `enabled()` is False, the source is not in
  `sources.ALL`, and every call is refused before any cache read, hook or request. Turning it off mid-request drops
  the answer.
- Signed only: every gateway call goes through the host's `signed_json("qb", ...)`; the host is imported inside the
  first enabled call (`default_host()`), never on import. Nothing here calls `connect()`: a missing, expired or
  invalid session raises `ConnectionNeeded` (`connection_required`), a verification demand `VerificationNeeded`
  (`verification_required`), an absent helper `ConnectionNeeded(reason="helper_missing")`. Gateway errors keep only
  the typed status / code / `retry_after` / `retry_mode`; cancel, deadline and a clear in flight (`superseded`) stay
  typed too. None of them becomes an empty result. All errors subclass `catalog_matching.SourceUnavailable`.
- Ids: canonical decimal only (`[1-9][0-9]{0,18}`); an answer naming another id is refused and never cached.
- Caches: tags 5 min / 500, searches 60 s / 128, "no such song" 30 s / 256 (the extension's TTLs). `forget(id)` drops
  that song's tags (the signed session belongs to the host and is cleared there). No ticket or stream URL is cached
  by the source.
- One generation for the whole source: `clear()` and `forget(id)` both bump it. Every `search`, `lookup`, `info`,
  `art` and `resolve` call takes the generation it began in and checks it, with off / cancel / deadline, before every
  gateway request and retry, before each CDN hop, after the last bytes of the CDN probe and before it keeps or
  returns anything (cached hits included). A call that outlives a clear or forget ends with
  `QobuzError(reason="superseded")`: nothing it brought is cached or returned, and no lower quality is tried. The
  host fences its own session generation, but cannot see the CDN probe that follows, so the source does this
  itself.
- Stream (`resolve`): tags first (a streamable song with a known length), then ticket + `/dl/qbz` per quality
  (default `6`, lossless CD FLAC; at most `DL_ATTEMPTS` = 2 download calls per quality, the second only for
  `new_ticket` / `poll_existing`). The descriptor must name one URL, https on `streaming-qobuz-std.akamaized.net`
  (the manifest's only CDN permission), default port, no user info, no fragment, no `sample=true`, `fmt` 6 / 7 / 27
  only, an `etsp` expiry more than 60 s away; gateway-wrapped, R2 or any other host is refused. Then one bounded
  probe: `GET` with `Range: bytes=0-65535`, a cookie-free session of its own, no gateway or auth headers, each
  redirect hop (at most 3) checked before it is asked: the CDN host rule and the `etsp` rule apply to the first and
  the last hop alike, and a `Location` that can't be parsed (e.g. `https://[`) is refused as `url` without being
  asked or echoed. The first bytes must hold a FLAC `STREAMINFO` (an ID3v2 tag
  before it is skipped when it fits in the window): 16 or 24 bit, 44.1-192 kHz, mono/stereo, a known sample count.
  The file must not be more than 10 s shorter than the song, and must agree with the descriptor's bit depth /
  sample rate and with the quality asked for (6: 16-bit up to 48 kHz; 7: up to 24/96; 27: up to 24/192).
- The stream entry reports what the file says: `{"url", "headers": {"User-Agent"}, "mime": "audio/flac", "ext":
  "flac", "duration", "codec": "flac", "sample_rate", "bit_depth", "channels", "bitrate", "quality",
  "requested_format"}`. A hi-res request answered with a CD file is labelled `FLAC 16-bit/44.1 kHz`.
- `usable(id, entry)`: on, canonical id, `audio/flac`, still on the CDN host, `etsp` more than 60 s away (a URL
  without `etsp` is accepted, an unreadable one refused: the same rule resolve applies to every hop).
- Numbers: a JSON number counts only in (0, 2^53]; a huge int, NaN or infinity is treated as missing (compared,
  never converted, so it can't raise `OverflowError`), which ends in the typed refusal of whatever needed it (no
  song length, an unreadable descriptor `bit_depth` / `sampling_rate`, another id). CDN `Content-Length` /
  `Content-Range` are read only as 1-15 ASCII digits.
- Logs carry the song id, the quality and a result code; never a URL, query, ticket, resource hash or body.

## Limitations (for integration)

- Fixture-only: no live gateway, ticket or CDN request has been made; the descriptor shape is the one
  `parseDownloadInfo` reads, the CDN host the one the manifest permits. Real proof waits for a Connected session.
- Integrated as in [signed_integration.md](signed_integration.md): the entry says `protocol: "progressive"`, and the
  source's `media_url` hook lets the streamer's checked pool fetch only Qobuz's CDN host, every redirect hop checked
  before it is asked. The streamer keeps `codec`, `sample_rate`, `bit_depth`, `channels`, `duration`, `bitrate`;
  Song info's quality label comes from those checked values.
- A FLAC whose ID3v2 tag is larger than the 64 KiB probe window is refused as not FLAC.
- `can_keep` stays False until keeping a gateway stream is proven.
