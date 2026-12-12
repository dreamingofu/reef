# Deezer (`sources/deezer.py`, `sources/gateway_audio.py`)

> **Retired (2026-12-12).** Deezer is no longer a Reef source: nothing at runtime imports, lists or calls it. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

Key `dz`, name Deezer. Song search, one song's tags and cover art from Deezer's public API; the song's own
full-length FLAC through the signed `api.zarz.moe/v2` gateway (signed-session scope `dz`,
`docs/sources/signed_session.md`).

**Status: component only, fixture-tested.** Not in `sources.ALL`, no `deezer` setting yet (so `enabled()` is
False), `can_keep` False, `describe()` adds `requires_connection: True`, `playback: "direct"`, `catalog_only: False`.
No request has been made to Deezer, the gateway or the CDN from Reef; every behaviour below is proven by
`tests/test_deezer.py` (and `tests/test_gateway_audio.py` for the shared download) against fakes, the root's
independent encryption fixture and media FFmpeg / LibreSSL make in the test.

## Provenance

Mornye registry (`sources/provenance/mornye-registry.json`, entry `deezer`): version 1.3.7, package
`https://raw.githubusercontent.com/zarzet/SpotiFLAC-Extension/main/extensions/deezer.sflx`, sha256
`368c0cab332c03fc77abc45bc6363fa6ff317f8fa08ef8a0bf2e25c6ac2aad47` (archive checked 2026-10-22; its `index.js`
sha256 `2192b26379b7879906ffa32de77525c0fbaf12e9ae60b6845c95f3f8ef6f3efc`, `manifest.json`
`1440e73dcd86db022e3296abba8e950559d933745e252831a667f9070e164048`). The manifest's `signedSession.appVersion` is
`deezer@1.3.5`; the host scope uses it. Apache-2.0 registry (`sources/provenance/LICENSE`, `NOTICE`). The
JavaScript was read as data and never run; no code was copied. Function names below are the extension's.

## Requests (as the pinned JS makes them)

| what | request |
|------|---------|
| search | `GET https://api.deezer.com/search?q=<q>&limit=<1..50>` → `{data: [track]}` (`searchOne`, filter `track`) |
| one song | `GET https://api.deezer.com/track/<id>` (`fetchTrackData`) |
| cover | the album's `cover_xl`/`cover_big`/`cover_medium`/`cover` on `*.dzcdn.net` `/images/cover/<md5>/…`, raised to `1400x1400` (`highestQualityDeezerCoverURL`) |
| ticket | signed `POST /tickets` `{"capability": "download_ticket", "provider": "dzr", "resource_hash": sha256hex("dzr:track:https://www.deezer.com/track/<id>")}` (the full URL, lower-cased, is the hashed id) |
| audio | signed `POST /dl/dzr` `{"id": "<id>", "type": "track", "platform": "deezer", "url": "https://www.deezer.com/track/<id>"}` with `X-Zarz-Ticket` |

Metadata: no cookies, no environment proxies/netrc, redirects only on `api.deezer.com`, bodies ≤ 2 MiB and 20 s,
JSON ≤ 12 deep and ≤ 20000 values, one retry for a dropped connection or a 5xx. Deezer's own error objects (answered
with 200) are typed: code 800 `not_found`, 4 (quota) `rate_limited`, others `api_error`. Fields
(`formatTrack`): id (int or digits, must be the asked id), `title` (else `title_short`), main/featured
`contributors` (else `artist.name`), `album.title`, `duration`, `isrc`, `explicit_lyrics` /
`explicit_content_lyrics` (`isTruthyMetadata`). **`preview` is never read**, not even when it is the only URL.
Ids are canonical ASCII decimals `[1-9][0-9]{0,18}` (no leading zero, no `deezer:` prefix); anything else is
refused before any request. Cache: songs 300 s, searches 60 s, 500 entries (`metadataCacheTtlMs`,
`metadataCacheMaxEntries`), fenced by `clear()` and per song by `forget(id)` exactly as the Tidal adapter.
`info()` looks the song up cold; the `hint` is ignored.

Not ported: the private web gateway (`gw-light.php`, its token, `SNG_CONTRIBUTORS`), album/artist/playlist pages,
ISRC lookups, URL handling, the configurable resolver base URL, and `dl.musicdl.me` (in the manifest's permissions,
but nothing in the pinned JS needs it).

## The descriptor (`resolveDescriptorDownloadURL`, `descriptorRequiresClientDecryption`)

- `success` must be the boolean `true`; `id`/`track_id`, when present, must be this id (`other_id`); a truthy
  `is_preview` is `preview`; `deezer_format`, when present, must be `flac` (any case).
- Booleans are read like `parseBoolean`: a JSON boolean or the strings `"true"`/`"false"` (trimmed, any case);
  absent is "no answer". Any other present value (`1`, `"0"`, `"yes"`) is refused (`descriptor`) rather than
  guessed.
- URL: `direct_download_url` when `direct_downloadable` is true, else `download_url`, else `direct_download_url`.
- Encryption: `requires_client_decryption` when present, else `!direct_downloadable` when present, else
  `deezer_encrypted` (default false). Two of these fields that disagree about the same bytes
  (`requires_client_decryption` vs `deezer_encrypted`, or, without the first, `!direct_downloadable` vs
  `deezer_encrypted`) are refused (`descriptor`), never resolved by precedence.
- The URL must be `https` on a proper subdomain of `dzcdn.net` (label boundary), port 443 or none, no userinfo or
  fragment, and not a preview host (no label containing `preview`, e.g. `cdns-preview-d.dzcdn.net`). Each redirect
  hop is re-checked before it is asked; CDN requests carry only `User-Agent` (and `Range` for a probe).

## Media

**Unencrypted → direct.** A `Range: bytes=0-65535` probe must show a FLAC stream with a valid STREAMINFO whose
length is the song's (see *Length*); a 206 must carry `Content-Range: bytes 0-N/<total>`. The entry is the proxy shape (`protocol: "progressive"`, checked CDN URL,
`codec flac`, depth/rate/channels from STREAMINFO, `quality: "FLAC"`). `usable()` re-checks its URL.

**Encrypted → materialized.** `gateway_audio.download_file` fetches the whole file into a private 0600 file (≤ 1.5
GiB; a `Content-Length`, when sent, must be met — a body that ends short is `network`; one without a length is
read to its end; one retry from an empty file after a dropped connection/5xx; ≤ 240 s, cancel/fence after every
chunk and at the very end). Then the patterned transform (`decryptDownloadedFile` → `patternedFileTransform`):

- key: `md5hex = md5(id as ASCII)` (lower-case hex, as ASCII bytes); `key[i] = md5hex[i] ^ md5hex[i+16] ^
  "g4el58wc0zvf9na1"[i]` for i in 0..15 (`generateBlowfishKeyHex`; **not** the older `jo6aey6haid2Teih9`);
- Blowfish-CBC (`Cryptodome.Cipher.Blowfish`, the vetted `pycryptodomex` already in `requirements.txt`; no
  hand-written cipher), no padding, IV `0001020304050607`, a **fresh** cipher for each transformed block;
- blocks of 2048 bytes counted from the file's start: every third **complete** block (indices 0, 3, 6, …) is
  decrypted, all others copied unchanged, and a short final block is never transformed.

The decrypted file must start with a FLAC STREAMINFO, agree with FFprobe (one `flac` stream, format `flac`, length
± 0.5 s, rate, channels), and **decode whole**: FFmpeg (`-xerror`, stop at the first error) decodes it into a
throwaway FLAC whose STREAMINFO sample count must equal the file's own; a cut, garbled (wrong key, plaintext marked
encrypted) or HTML body fails here. Then the length check, SHA-256, and publish under the store lock. The entry's
bytes are the plaintext, unchanged:

```python
{"file": "/<tmp>/reef-audio-<pid>-<random>/<32 hex>.flac", "mime": "audio/flac", "ext": "flac", "duration": s,
 "codec": "flac", "bit_depth": 16, "sample_rate": 44100, "channels": 2, "bytes": n, "sha256": hex,
 "protocol": "file", "quality": "FLAC", "materialized": {"id": "<16 hex>", "source": "dz"}}
```

The encrypted download and the decode check are deleted as soon as they're used; every failure deletes everything.
No upstream Range is ever used under the cipher (alignment would break); serving ranges is the local file's job.

**Length.** The catalog's whole-second duration against the file: within `min(10 s, 1.5 s + 3 %)`. A 1 s file of a
5 s song is `duration`; ≤ 35 s of a song over 45 s is `preview`.

**Dependencies.** A missing `Cryptodome` is `DependencyMissing(reason="crypto_missing")` (install hint), a missing
FFmpeg `DependencyMissing(reason="ffmpeg_missing")`; both before anything is downloaded. Nothing is imported or
touched on disk at import time (the cipher is imported on first use).

**Fixture proof.** The root fixture `/tmp/reef-deezer-root-fixture` (a real 5 s stereo 16 bit 44.1 kHz FLAC, 383257
bytes, 187 complete blocks + 281-byte tail, encrypted block by block by LibreSSL 3.3.6 `openssl enc -bf-cbc` for
track 3135556, key `6c6c666b39662c37652575603c643439`) goes through the real adapter (fake gateway and CDN) and
comes out with the plaintext SHA-256 `5954a69c…39b94a`, FFprobe 5 s / stereo / 44.1 kHz / 16 bit, the tail
untouched, Range 200/206/suffix 206/416 through Flask `send_file` and a seek decode. More boundary cases
(1, 2047, 2048, 2049, 4096, 6143–6145, … bytes) are encrypted by `/usr/bin/openssl` in the test, never by the code
under test.

## Errors, fences, files

As the Tidal adapter (`docs/sources/tidal.md`): host errors keep their type (`ConnectionNeeded`,
`VerificationNeeded`, gateway status / `rate_limited` / `provider_unavailable` with `retry_after`/`retry_mode`,
`cancelled`, `deadline`, `superseded`); never `connect()`, never a fallback to another source. Retries: 2 attempts,
`new_ticket` mints a new ticket, `poll_existing` keeps it; `TRACK_NOT_FOUND`-style codes are a final `not_found`.
A resolve's fence starts before its metadata lookup; `forget(id)`/`clear()`/switch-off at any step (during the
final CDN chunk, after the decrypt, after FFmpeg, after FFprobe, at the SHA, inside the publish) deletes the file
and raises `superseded`. Private 0700 directory, random 0600 names; no id, URL, ticket or key in any path, log or
error. `usable()` uses `gateway_audio.file_entry_ok` for files.

## Integration

Registered, flagged, served and fenced as described in [signed_integration.md](signed_integration.md): off by
default, never connects by itself, its files served from its own store and its direct files through the checked pool.

## Not done

- Live gates (owner): a real Connect for scope `dz`; a real `/tickets` + `/dl/dzr` answer (which fields it sets,
  whether `utils.sha256` is lower-case hex of the full URL); real CDN hosts/lifetimes; a real encrypted song
  decrypting with this key; AVPlayer playback of the served FLAC.
