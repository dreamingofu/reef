# Amazon Music (`sources/amazon.py`, `sources/gateway_audio.py`)

> **Retired (2026-12-12).** Amazon Music is no longer a Reef source: nothing at runtime imports, lists or calls it. The code and
> this page stay for the isolated tests only. Where this page says otherwise, it describes what shipped before.

Key `am`, name Amazon Music. Song search, one song's tags and cover art from Amazon Music's public web endpoints
(US catalog); the song's own full-length FLAC through the signed `api.zarz.moe/v2` gateway (signed-session scope
`am`, `docs/sources/signed_session.md`), decrypted (CENC) and decoded on the server.

**Status: component only, fixture-tested.** Not in `sources.ALL`, no `amazon_music` setting yet (so `enabled()` is
False), `can_keep` False, `describe()` adds `requires_connection: True`, `playback: "direct"`, `catalog_only: False`.
No request has been made to Amazon, the gateway or the CDN from Reef; every behaviour below is proven by
`tests/test_amazon.py` against fakes, the root's independent CENC fixture and media FFmpeg makes in the test.

## Provenance

Mornye registry (`sources/provenance/mornye-registry.json`, entry `amazon`): version 2.3.14, package
`https://raw.githubusercontent.com/zarzet/SpotiFLAC-Extension/main/extensions/amzn.sflx`, sha256
`add6db2eab125bc7c07d99a560f78b37949518f89958f3decb7a9fcee71c6d56` (archive checked 2026-10-22; its `index.js`
sha256 `e2e5baa0612a26bcbd8acd0f402879eedc21a3aff881ece5a4ff50b66522f097`, `manifest.json`
`713781db71f9ea42a22850f6efc73fbd65a15734c2db7afdde571a69e2c1533a`). The manifest's `signedSession.appVersion` is
`amzn@2.3.12` (the JS header also says 2.3.12) while the archive is 2.3.14; the host scope uses the manifest's value.
Apache-2.0 registry (`sources/provenance/LICENSE`, `NOTICE`). The JavaScript was read as data and never run; no
code was copied. Function names below are the extension's.

## Requests (as the pinned JS makes them)

| what | request |
|------|---------|
| public config | `POST https://music.amazon.com/config.json?skipToken=false&clientApplication=skyfire`, headers `User-Agent`, `Accept: application/json` only (`initSession`) |
| search | `POST https://na.mesk.skill.music.a2z.com/api/showSearch` body `{filter: '{"IsLibrary":["false"]}', keyword: '{"interface":"…SearchKeywordClientInformation","keyword":q}', suggestedKeyword: q, userHash: '{"level":"LIBRARY_MEMBER"}', headers}` (`callShowSearch`) |
| one song | `POST https://na.mesk.skill.music.a2z.com/api/showHome` body `{deeplink: '{"interface":"DeeplinkInterface.v1_0.DeeplinkClientInformation","deeplink":"/tracks/<ASIN>"}', headers}` (`callShowHome`) |
| one song, skeleton page | `POST https://na.mesk.skill.music.a2z.com/api/cosmicTrack/displayCatalogTrack` body `{id: "<ASIN>", userHash: '{"level":"LIBRARY_MEMBER"}', headers}`, page URL `https://music.amazon.com/tracks/<ASIN>` (`callDisplayCatalogTrack`, from `handleTrackUrl`) |
| ticket | signed `POST /tickets` `{"capability": "download_ticket", "provider": "amazeamazeamaze", "resource_hash": sha256hex("amazeamazeamaze:track:<asin lower-cased>")}` |
| audio | signed `POST /dl/amazeamazeamaze` `{"asin": "<ASIN>", "codec": "flac"}` with `X-Zarz-Ticket` (`callZarzMedia`) |

Skill requests: `Content-Type: text/plain;charset=UTF-8`, `User-Agent`, `Origin: https://music.amazon.com`,
`Referer` the page URL. Their body's `headers` is `buildHeaders`' JSON: the config's deviceId, sessionId, version,
displayLanguage and CSRF triple, `x-amzn-authentication` with an **empty** `accessToken` (anonymous, no owner
auth), US domain/currency, UTC. When mesk is unreachable or answers 5xx, the same body goes once to the exact
`https://na.web.skill.music.a2z.com/api/<endpoint>`; another refused answer (4xx other than 404, e.g. 403/429)
gets one fresh config and one more try (`refreshSession`); 404 is `not_found`, 429 at the end `rate_limited`. No redirects are followed. Bodies ≤ 4 MiB and 20 s; JSON ≤ 40 deep, ≤ 200000 values; widget
walks stop at depth 24 (the JS stops at 20). No cookie is kept or sent (none from a browser, none from the answers),
no environment proxy/netrc.

**Config.** `deviceId`, `sessionId`, `csrf.token`, `csrf.ts`, `csrf.rnd` must all be present printable-ASCII strings
(numeric ts/rnd are taken as digits); otherwise the source is `config_unavailable` — the extension's random
fallback session is deliberately not ported. `version`, `displayLanguage`, `musicTerritory` default to the JS's
constants when absent. The config is held in memory for 30 min, dropped by `clear()`, written only if no `clear()`
ran meanwhile, and never logged, returned or put in an error.

**Songs.** ASINs are canonical `B[0-9A-Z]{9}` (ASCII, upper case, `ASIN_REGEX`); anything else is refused before
any request. A song row is a `…WidgetsInterface.DescriptiveRowItemElement` or `…SquareHorizontalItemElement` whose
`primaryTextLink`/`primaryLink` deeplinks name exactly one song: `/albums/<album>?trackAsin=<ASIN>` or
`/tracks/<ASIN>` (relative or on `music.amazon.com`). Title `primaryText` (`textValue`: text / defaultValue /
observer.defaultValue; a number is text only while finite and at most 10^15 in size, so a huge integer or an
infinity leaves the row without a title, which skips it, and a record without a name is `malformed`), artist
`secondaryText1` → `secondaryText2` → `secondaryText`, length `secondaryText3` (MM:SS), explicit from
`[Explicit]`, an `E` tag or `explicitAriaLabel`.

- Search (`parseSearchResults`, songs only): rows inside `VisualShovelerWidgetElement`,
  `FeaturedShovelerWidgetElement`, `DescriptiveShowcaseWidgetElement`, in order, no repeats, at most 15. A row with
  no length shows 0 (unknown), never a guess. Search rows are not cached as song metadata.
- One song (`parseTrackFromResponse`, narrowed): only rows and schema.org JSON-LD records (the page's `innerHTML`
  strings: `MusicRecording`, or `MusicAlbum.track[]` items) whose `@id`/`url` names this very ASIN count. The exact
  row wins for title/artist/length; the record gives title/artist/length/ISRC when no row does. The album's name is
  used only when the album record lists this ASIN. The page header (`headerText`, usually the album) never becomes
  the song's title or artist, and the album's artist never becomes the song's. A page whose songs are all other
  ASINs is `other_id` (no regional/foreign relabelling, no loose title match); nothing at all is `not_found`.
- Skeleton song pages: the live showHome `/tracks/<ASIN>` answer is now (2026-10-23) a skeleton naming no song (only
  `WebSite` JSON-LD; its gallery template's `onCreated` itself calls `displayCatalogTrack?id=<ASIN>`). When the
  parser finds nothing there (`not_found` from the page, not a 404), and only then, the source checks that no
  `clear()`/`forget(id)`/off happened, makes one `displayCatalogTrack` call for the same exact ASIN through the same
  anonymous, bounded skill transport, and reads it with the same strict parser: its exact row and `MusicRecording`
  name the song, and a page about another (regional) ASIN is still `other_id`. Any other first answer (`other_id`,
  `malformed`, 404, 429, 5xx, network, `superseded`) is returned as is, with no second call. No album-page or search
  fallback, song.link, Spotify or Deezer lookups; never the signed host.
- Art: only `https://m.media-amazon.com/images/I/<id>.<jpg|png>` (the size token `._…_.` removed, as `fixImageUrl`).

Cache: songs 180 s (`cacheTtlMs`), searches 60 s, 500 entries, fenced by `clear()` and `forget(id)` like Tidal.
`info()` looks the song up cold; the `hint` is ignored; an unknown length is left out.

## The descriptor (`callZarzMedia`)

The answer is an array (non-empty, its first item an object) or an object with `audio`:
`audio.url` must be `https` on a proper subdomain of `cloudfront.net` (the manifest's `*.cloudfront.net`; port 443
or none, no userinfo/fragment; every redirect hop re-checked first). `audio.codec` (`normalizeAudioCodec`; absent
means flac) must be `flac`: `opus`, `eac3`, `ac4` (Atmos) and anything else are `unsupported_quality`, never played
as something else. `audio.key`: absent/blank = none, else exactly 32 hex digits (a 16-byte CENC key; `kid:key` or
any other form is `key`). `asin` on the answer, `meta` or `audio`, when present, must be this ASIN (`other_id`); a
truthy `preview`/`isPreview`/`is_preview` is `preview`. `sampleRate` / `bitDepth|bitsPerSample` must be positive
integers when present (null or the integer 0 = unknown; `false`, `true`, a float, a string, a huge or out-of-range
number is `descriptor`); when both bit-depth aliases give one they must agree (`descriptor`), and a claim must then
equal the decoded file's (`quality`). `meta` and `cover` are not used for the song's tags (the catalog's are). A
song whose catalog length is unknown is refused (`duration`) before the gateway is asked: without it a short file
couldn't be told from the song.

## Media: always materialized

1. `gateway_audio.download_file`: the whole file into a private 0600 `.bin` (≤ 1.5 GiB; a sent `Content-Length`
   must be met; one without is read to its end; ≤ 240 s; cancel/fence per chunk and at the end). Only `User-Agent`
   goes to the CDN: never a gateway header, ticket, cookie or environment credential.
2. `inspect_media`: a raw `fLaC` stream, or an MP4 whose top-level boxes are whole and known, beginning `ftyp`,
   with one `moov` (≤ 16 MiB) and an `mdat`; the moov holds exactly one `trak`, a sound track (`hdlr soun`) whose
   `stsd` has exactly one sample entry: `fLaC`, or `enca` with one `dfLa` and one `sinf` (`frma` `fLaC`, `schm`
   `cenc`, `schi/tenc` protected with an 8- or 16-byte per-sample IV). Another codec, another scheme (`cbcs`, …),
   two tracks or a malformed box is refused before FFmpeg runs. Protected media without a key is `encrypted`; a key
   for unprotected media is `key` (the descriptor contradicts the file).
3. One fixed local FFmpeg run, no shell, stdin closed, stderr discarded, minimal env, timeout, cancel/fence every
   0.2 s, output size watched (gateway_audio.run_tool):

   ```
   ffmpeg -nostdin -hide_banner -loglevel error -xerror -protocol_whitelist file [-decryption_key <32 hex>]
          -f mov|flac -i file:<private>.bin -map 0:a:0 -vn -sn -dn -map_metadata -1 -c:a flac -threads 2
          -fs <cap+1> -f flac -y file:<private>.flac
   ```

   It decrypts (the extension's `ffmpeg.mov_key` strategy) and decodes the one audio stream, then encodes it
   losslessly as FLAC: the decoded samples are unchanged and STREAMINFO carries the real sample count; `-xerror`
   makes a wrong key or cut samples fail instead of producing a short file. The encrypted `.bin` is deleted right
   after.
4. FFprobe and Reef's own STREAMINFO read must agree (± 0.5 s, rate, channels); the decoded length must match the
   MP4's own `mdhd` length (± 0.5 s, when it has one) and the song's catalog length (`min(10 s, 1.5 s + 3 %)`; 1 s
   of a 5 s song is `duration`, ≤ 35 s of a song over 45 s `preview`); the gateway's depth/rate claims must be
   the file's (`quality`). Then SHA-256 and publish under the store lock:

```python
{"file": "/<tmp>/reef-audio-<pid>-<random>/<32 hex>.flac", "mime": "audio/flac", "ext": "flac", "duration": s,
 "codec": "flac", "bit_depth": 16, "sample_rate": 44100, "channels": 2, "bytes": n, "sha256": hex,
 "protocol": "file", "quality": "FLAC", "materialized": {"id": "<16 hex>", "source": "am"}}
```

**The key.** Root-approved tradeoff: FFmpeg's `-decryption_key` only takes the key as an option value, so it is in
that one process's argv while FFmpeg runs (visible to same-user process inspection). It is never logged (run_tool
logs nothing and discards stderr), never written to a file, never in a path, an error, the entry or a log line, and
the process is always reaped. No PyAV or hand-written libav binding was added to hide it. Tests use only the root's
public fixture key.

**Fixture proof.** The root fixture `/tmp/reef-amazon-root-fixture/encrypted.mp4` (a real 5 s stereo 16 bit
44.1 kHz FLAC-in-MP4 that FFmpeg encrypted as CENC AES-CTR with the public key `00112233…eeff`, KID
`10213243…0e0f`, 376447 bytes, SHA-256 `65fed7f7…02399b`) goes through the real adapter (fake gateway and CDN)
and comes out as a FLAC whose decoded PCM SHA-256 is the root's `051a3852…84d087`, STREAMINFO 220500 samples,
FFprobe flac/44.1 kHz/2 ch/16 bit, Range 200/206/suffix 206/416 through Flask `send_file` and a seek decode.

## Errors, fences, files

As the Tidal adapter (`docs/sources/tidal.md`): host errors keep their type; never `connect()`, never another
source as a fallback. Retries: 2 attempts, `new_ticket` mints a ticket, `poll_existing` keeps it (operation
`ticketID`); `TRACK_NOT_FOUND`/`CODEC_UNAVAILABLE`-style codes are a final `not_found` (no codec fallback: only FLAC
is asked). A resolve's fence starts before its metadata lookup; `forget(id)`/`clear()`/switch-off at any step
(during the final CDN chunk, after the box check, after FFmpeg, after FFprobe, at the SHA, inside the publish)
deletes the file and raises `superseded`; `clear()` also drops the web config. `usable()` accepts only a live
materialized file (`gateway_audio.file_entry_ok`). Missing FFmpeg is `DependencyMissing(reason="ffmpeg_missing")`
before anything is downloaded. Logs carry the ASIN and a result word only.

## Integration

Registered, flagged, served and fenced as described in [signed_integration.md](signed_integration.md): off by
default, never connects by itself, its files served from its own store and its direct files through the checked pool.

## Not done

- Regional catalogs/home feeds, albums/artists/playlists, foreign/regional ASIN resolution, Opus/E-AC-3/AC-4.
- Live gates (owner): a real anonymous `config.json` answer and real showSearch/showHome shapes (the fixtures follow
  the pinned parsers, not a captured answer); a real Connect for scope `am`; a real `/dl/amazeamazeamaze` answer and
  CloudFront file (box layout, scheme, key form, whether real files are fragmented); AVPlayer playback.
