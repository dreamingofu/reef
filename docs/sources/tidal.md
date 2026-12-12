# Tidal (`sources/tidal.py`, `sources/gateway_audio.py`)

> **Retired (2026-12-12).** TIDAL is no longer a Reef source: nothing at runtime imports, lists or calls it. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

Key `td`, name Tidal. Song search, one song's tags and cover art from TIDAL's public web endpoints; the song's own
full-length lossless audio from **Reef's direct TIDAL client** ([tidal_direct.md](tidal_direct.md)) through the
default connection service ([direct_providers.md](direct_providers.md)). Off unless the `tidal_web` setting is on.

## Production audio: the official manifest

`resolve(id)` with the default host (anything with `tidal_manifest` and `tidal_is_current`, which
`provider_connections.ProviderConnections` is):

1. The song's public metadata first (`track(id)`), so its real catalog length is known.
2. `host.tidal_manifest(id, quality, expected_s=<that length>)`: TIDAL's official `GET /v2/trackManifests/<id>`
   with the linked account's bearer, at the configured quality only (`LOSSLESS` → `FLAC`, `HI_RES_LOSSLESS` →
   `FLAC_HIRES`; no step-down). The client refuses previews, DRM, other formats and a stream shorter than the song
   before Reef sees anything; the answer must also say `kind: dash`, `presentation: FULL`, `drm: false`, the asked
   quality and carry an integer `auth_generation`, else `stream_refused` (`manifest`).
3. The accepted DASH materializer below (segments from TIDAL's CDN without any authorization header, real FFmpeg
   conversion to one FLAC file, FFprobe + STREAMINFO, timeline / full length / probed quality). Its deadline budget,
   every fence and the publish require both the source's own fences **and** `host.tidal_is_current(generation)`:
   a Disconnect, a new session or a terminal refusal by TIDAL while it runs publishes nothing (`superseded`).
4. The published file is bound to `(materialization id, auth_generation)` inside the source, and the entry carries
   `auth_generation`. `usable()` (which streamer calls before headers, after opening, and before and after every
   read) refuses it unless that is still the live linked session's generation: the cached file stops at once even
   when the session ended without any route (TIDAL refusing a refresh for good on another song's call). A
   re-resolve then needs a fresh manifest from the current session.

No `/tickets`, `/dl/tid`, BTS or direct-URL path, no foreign audio and no fallback is ever taken with the default
host; its `signed_json` refuses everything. Direct client errors map by their typed `code` to this source's errors
with fixed text (`_from_direct`): `setup_required` → `ConnectionNeeded` reason `setup_required` / `config_invalid`
(the server isn't set up: `tools/configure_tidal.py`), `connection_required` → `ConnectionNeeded` `not_connected` /
`expired`, `stream_refused` → `StreamRefused` with its reason (`preview`, `encrypted`, `unsupported_format`,
`client_not_entitled`, `not_found`, ...), `provider_unavailable` → retryable `TidalError` with status and
`retry_after`, the rest (`superseded`, `cancelled`, `deadline`, `protocol_error`, `request_refused`,
`store_error`) → `TidalError`. Proven end to end against fake TIDAL hosts and FFmpeg-made DASH media in
`tests/test_tidal_direct_integration.py`; no live TIDAL audio yet.

## Offline reference: the retired gateway path

Everything from here to "Materialization" describes the signed `api.zarz.moe/v2` gateway protocol the first
adapter used. It runs only with an injected offline fixture host that lacks `tidal_manifest`
(`tests/test_tidal.py`); production never selects it. The DASH parser (`parse_mpd`), quality and length checks and
the materializer are shared with the production path above.

## Provenance

Mornye registry (`sources/provenance/mornye-registry.json`, entry `tidal-web`): version 1.2.9, package
`https://raw.githubusercontent.com/zarzet/SpotiFLAC-Extension/main/extensions/tidal-web.sflx`, sha256
`48a65e8c1c8ae2731f56ef73cefdc2534e593a01654a9b3dc793f8a1da8aef69` (archive checked 2026-10-22; its `index.js`
sha256 `e683f91d6ed50978fc05135f25c1c3bf6cad170eddce6c4af69f80e3d647d237`, `manifest.json`
`a4749a48fdfdefc6c2f2a3bbd49ce50781374403aa35c0935556c4d99ed84d24`). The manifest's `signedSession.appVersion` is
`tidal-web@1.2.5` even though the archive is 1.2.9; the host scope uses the manifest's value. The registry is
Apache-2.0 (`sources/provenance/LICENSE`, `NOTICE`). The extension's JavaScript was read as data and never run; no
code was copied. Function names below are the extension's, for cross-reading.

## Requests (as the pinned JS makes them)

| what | request |
|------|---------|
| search | `GET https://tidal.com/v1/search/tracks?countryCode=US&locale=en_US&deviceType=BROWSER&query=<q>&limit=<1..50>&offset=0` |
| one song | `GET https://tidal.com/v1/tracks/<id>?countryCode=US&locale=en_US&deviceType=BROWSER` |
| cover | `https://resources.tidal.com/images/<album.cover uuid, - as />/1280x1280.jpg` (redirect; the only track art size the JS uses) |
| ticket | signed `POST /tickets` `{"capability": "download_ticket", "provider": "tid", "resource_hash": sha256hex("tid:track:<bare id>")}` |
| audio | signed `POST /dl/tid` `{"id": "<id>", "quality": "LOSSLESS"}` with `X-Zarz-Ticket: <ticket_id>` |

Metadata requests carry `x-tidal-token: 49YxDN9a2aFV6RTG`: the manifest's `publicToken` setting default, labelled
"Public Web Token" — a public client token shipped in the extension, not an owner credential. The metadata session
keeps no cookies, ignores environment proxies/netrc, refuses redirects off `tidal.com`, bounds bodies at 2 MiB and a
body's time at 20 s, and retries once for a dropped connection or a 5xx. Cache: song metadata 300 s, searches 60 s,
500 entries each (the JS's `metadataCacheTtlMs`, `searchCacheTtlMs`, `metadataCacheMaxEntries`), fenced by
`clear()` and per song by `forget(id)`: `forget(id)` drops the song's metadata and every remembered search carrying
it; a `track()` fetch that a `forget(id)` overtakes raises `superseded` and keeps nothing (the check and the cache
write share one lock), and a search that one overtakes still answers but keeps neither the forgotten song nor its
listing. `forget(id)` never sets the abort event, so other songs' audio goes on. `info()` looks a song up by id cold; the `hint` is ignored (no fabricated tags). Track ids are canonical
ASCII decimals `[1-9][0-9]{0,18}`; anything else is refused before any request.

`utils.sha256` in the JS is taken to return lower-case hex (as for the Qobuz adapter); this is unverified live.
`ticket_id` (or `ticket`) from the answer must match the host's ticket character set.

Not ported: mirrors (`mirrorBaseURLs`, `/track/?id=`), Dolby Atmos (`endpoint: "manifests"`, `EAC3_JOC`),
album/artist/playlist pages, credits, lyrics, `checkAvailability`, `handleUrl`.

## Gateway answers and errors

Every host error keeps its type (`_from_host`): `ConnectionRequired` → `ConnectionNeeded` (offer Connect),
`VerificationRequired` → `VerificationNeeded`, `ProviderUnavailable`/`GatewayError` → `TidalError` with `status`,
`gateway_code`, `retry_after`, `retry_mode`, `retryable` (429 = `rate_limited`), and `cancelled`, `deadline`,
`superseded`, `network_error`, `protocol_error`, `request_refused`, `store_error` as reasons. All are
`catalog_matching.SourceUnavailable`. Nothing here calls `connect()`/`complete()`; a missing session is an error,
never an empty success. A missing `sources.signed_session` module is `ConnectionNeeded(reason="helper_missing")`.

Retries (fetchDownloadInfo, API part only): at most 2 attempts per quality; `retry_mode: new_ticket` (retryable)
mints a new ticket, `poll_existing` keeps the same ticket; a wait is capped at 5 s and never past the deadline
(30 s for the gateway part). Any other code stops. The host itself retries 503 `same_operation`.

Quality (`buildFallbackQualities`, `satisfiesQuality`): default `LOSSLESS` (CD FLAC, ≤ 16 bit / ≤ 48 kHz).
`HI_RES_LOSSLESS` (> 16 bit) falls back to `LOSSLESS` only when the gateway confirms the higher tier is absent (it
answers a lower tier, a preview, or a `TRACK_NOT_FOUND`/`QUALITY_UNAVAILABLE`-style code); any other failure stops.
The gateway's claim only selects; the probed file decides: a file whose real depth/rate isn't the tier, or isn't
what the gateway claimed, is refused (`quality`). `HIGH`, `LOW`, `DOLBY_ATMOS` and anything else are refused
(`unsupported_quality`) before any request; an `audioMode` other than `STEREO` is refused.

`/dl/tid` answer (`fetchAPIDownloadInfo` → `parseManifestText`): `data.assetPresentation == "PREVIEW"` is refused;
`data.trackId`, when present, must be this id; `data.manifest` is strict base64 (≤ 1.5 MiB, ≤ 1 MiB decoded,
UTF-8):

- **BTS** (`{...}`): `encryptionType` absent or `NONE` and no `keyId` (else `encrypted`), `mimeType` `audio/flac`,
  `codecs` `flac`, `urls[0]` a checked CDN URL.
- **DASH MPD** (`<...>`): parsed with expat, refusing any DOCTYPE, entity/notation/attlist declaration, external
  reference, processing instruction or skipped entity (no expansion ever happens); ≤ 5000 elements, depth ≤ 12,
  attributes ≤ 4096 chars. Required: `type` static, one `Period`, exactly one audio `Representation`
  (`mimeType audio/mp4` on it or its `AdaptationSet`, `codecs flac`), one `SegmentTemplate` with absolute
  `initialization` (no `$` identifiers) and `media` whose only identifier is `$Number$`, `startNumber` honoured
  (default 1), `timescale` 1..10^7, no `presentationTimeOffset`, one `SegmentTimeline` of `S` with `d` 1..10^10,
  `r` 0..100000 (`-1` refused), ≤ 2000 segments, ≤ 2 h, and `mediaPresentationDuration` (if present) within 2 s
  of the timeline. `ContentProtection` anywhere → `encrypted`; `BaseURL`, `SegmentList`, `SegmentBase` refused.
  All numbers are matched as ≤ 12 ASCII digits before conversion (no huge ints, NaN or signs). `audioSamplingRate`
  must agree with the answer's `sampleRate`.

CDN URLs (both forms): `https` on a proper subdomain of `audio.tidal.com` or `manifest.tidal.com` (the manifest's
permissions; label boundary, so `audio.tidal.com.evil` and bare `audio.tidal.com` fail), port 443 or none, no
userinfo, no fragment, no control/quote/space characters; each redirect hop is re-checked before it is asked
(`urljoin` errors fail closed). CDN requests carry only `User-Agent` (and `Range` for the probe): never a
gateway header, ticket, cookie or environment credential.

## Media

**Direct (BTS FLAC).** A `Range: bytes=0-65535` probe; the bytes must start a FLAC stream with a valid STREAMINFO.
Its sample count / rate is the file's length, which must be within 10 s of the song (`validateDownloadedDuration`;
≤ 35 s of a song over 45 s is a `preview`); its depth/rate must meet the tier and the gateway's claim. The entry is
the ordinary proxy shape the current streamer already plays:

```python
{"url": <checked CDN URL>, "headers": {"User-Agent": ...}, "mime": "audio/flac", "ext": "flac", "duration": s,
 "codec": "flac", "bit_depth": 16, "sample_rate": 44100, "protocol": "progressive", "quality": "LOSSLESS"}
```

**DASH (materialized).** AVPlayer can't play DASH and Reef never hands DASH on as HLS or as a file.
`gateway_audio.download_segments` fetches the init segment and then each media segment in order (same URL checks;
≤ 32 MiB per segment, ≤ 1.5 GiB in all, 5 s connect / 15 s read, one retry per segment for a dropped connection or
5xx, the whole materialization ≤ 240 s, cancel/fence checked after every chunk and at the end of every body). Each
piece is checked before the next one is asked: the init must be `ftyp` + one `moov` holding exactly one `trak`, a
sound track (`hdlr` `soun`) whose `stsd` has exactly one sample entry, `fLaC` with its `dfLa` (an AAC, second FLAC
or video track muxed beside it is refused as `format` before FFmpeg runs, since `-map 0:a:0` could pick it); a segment must be `moof` + `mdat` (with optional `styp`/`sidx`/`prft`/`emsg`/`free`); any `encv`, `enca`,
`sinf`, `schm`, `tenc`, `pssh` or `senc` box is refused as encrypted (Reef has no keys and doesn't decrypt). A
403/401 is `expired`, 404/410 `missing`; an unasked 206 is refused.

The joined fMP4 is decoded and re-encoded losslessly by the local FFmpeg into FLAC: stream copy would leave
STREAMINFO's sample count 0 (no length), re-encoding writes the real one while the decoded samples are unchanged
(the test compares FFmpeg's PCM MD5 of input and output). Fixed arguments only:

```
ffmpeg -nostdin -hide_banner -loglevel error -protocol_whitelist file -f mp4 -i file:<private>.mp4
       -map 0:a:0 -vn -sn -dn -map_metadata -1 -c:a flac -threads 2 -fs <cap+1> -f flac -y file:<private>.flac
ffprobe -v error -protocol_whitelist file -f flac -show_entries stream=...:format=... -of json file:<private>.flac
```

Both tools are found as absolute regular executable files (PATH, then `/opt/homebrew/bin`, `/usr/local/bin`,
`/usr/bin`, `/bin`) and run without a shell, stdin closed, stderr discarded (never logged), a minimal environment,
a timeout, and the operation's cancel/fence/deadline checked every 0.2 s while they run (terminate, then kill,
always reaped). Inputs are only Reef's own private files. The output is watched while FFmpeg writes it: over
1.5 GiB is refused, never cut short. Then FFprobe (one audio stream, `flac` codec and format, a length) and Reef's
own STREAMINFO read of the actual bytes must agree (± 0.5 s), match the timeline (± 2 s), the song (± 10 s), the
tier and the gateway's claim. Only then is the file published:

```python
{"file": "/<tmp>/reef-audio-<pid>-<random>/<32 hex>.flac", "mime": "audio/flac", "ext": "flac", "duration": s,
 "codec": "flac", "bit_depth": 16, "sample_rate": 44100, "bytes": n, "sha256": hex, "protocol": "file",
 "quality": "LOSSLESS", "materialized": {"id": "<16 hex, random>", "source": "td"}}
```

FFmpeg is already a documented backend dependency (README / HANDOFF). Missing tools raise
`DependencyMissing(reason="ffmpeg_missing")` with an install hint, before anything is fetched.

**Files and lifetime.** One private directory per process under the system temp dir (`mkdtemp`, 0700, owned by
the server user), created on the first materialization (never on import), removed at exit; directories of dead
earlier Reef processes are swept when a new one is made. Each file is created `O_EXCL|O_NOFOLLOW` 0600 with a
random name: no id, URL, token or key is in any path, log or error. The store keeps at most 4 files / 2 GiB, each
≤ 6 h, oldest first. `forget(id)` deletes that song's file and fences its in-flight work (a resolve's fence is
taken before its metadata lookup, so a forget during that lookup counts too); `clear()` deletes all,
sets the abort event and fences everything. Publishing checks the fence under the store's lock, so an answer or
conversion that finishes after `clear()`/`forget()`/switch-off deletes its file and raises `superseded`; every
failure path deletes the partial fMP4 and FLAC. At most 2 materializations run at once in the process.
`gateway_audio.file_entry_ok(store, key, entry)` is the serving check: the path must be the live, unchanged
(same inode/size) file of that very publish (`materialized.id`), else False; `Tidal.usable()` uses it.

## Integration

Registered, flagged, served and fenced as described in [signed_integration.md](signed_integration.md): off by
default, never connects by itself, its files served from its own store and its direct files through the checked pool.

## Not done

- Live gates (owner): a TIDAL app client id set up on the server, a real linked account, real `trackManifests`
  answers (FULL, segment hosts, sample rates), real TIDAL init/segment box layouts against
  `check_fmp4_init`/`_segment`, CDN URL lifetimes, and AVPlayer playback of the served FLAC. The gateway-era gates
  (`/tickets`, `/dl/tid`, `resource_hash`) no longer apply to production.
