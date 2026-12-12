# Lyrics fragment search (`GET /api/search/lyrics`)

Find songs by a few words of their lyrics. Additive: no existing route, setting, cache format or dependency changes.
Implemented in `lyrics_search.py`; the route is `api_search_lyrics` in `app.py`; two small read/budget helpers were
added to `lyrics.py` (`get_within`, `lrclib_on` / `lrclib_ready`, `cached`). Tests: `tests/test_lyrics_search.py`.

## Request

```
GET /api/search/lyrics?q=PHRASE&source=KEY
```

| parameter | rule |
|-----------|------|
| `q`       | at least 3 words after normalising (below), at most 200 characters after trimming |
| `source`  | optional; an **enabled** source key as listed by `GET /api/sources` (`yt`, `sc`, `sp`, `ap`). Missing or empty: the default source (`sources.default_key()`, the `default_source` setting / `REEF_DEFAULT_SOURCE`), exactly as `/api/search` resolves a missing `src`. The ordinary route's `src` is not read here |

## Answers

- **200** a JSON **array** of Track objects, exactly the shape `/api/search?q=&src=` returns for that source (the
  source's own track dict, `source` set, then `kept` / `liked` / `nd_id?` and artist aliases from `_mark_kept`;
  for `yt` the blocklist is applied, as in `/api/search`). `[]` when nothing verified. Order = YouTube Music's
  discovery order; each canonical id once.
- **400** `{error, code: "invalid_query" | "unknown_source" | "source_disabled", reason: "", retryable: false}`:
  nothing was asked of any service. `unknown_source`: an explicit `source` that is not a registered enabled source;
  `source_disabled`: a registered source whose `enabled()` is now false.
- **503** `{error, code, reason, retryable}` with `Cache-Control: no-store`, plus `Retry-After: 2` when retryable:
  - `discovery_unavailable` / `ytmusic_off`, not retryable: YouTube Music is off (`ytmusic` setting /
    `REEF_YTMUSIC=0`);
  - `lyrics_unavailable` / `lrclib_off`, retryable: `lrclib` is not in the `lyrics_providers` setting (a Settings
    change brings it back);
  - `lyrics_search_unavailable` / `lrclib_paused`, retryable: LRCLIB is paused after a 401/403/429 or an outage
    (checked before discovery, and again before each candidate's LRCLIB request);
  - `discovery_unavailable` / `network` | `rate_limited`, retryable: the YouTube Music search failed;
  - `lyrics_search_unavailable`, retryable: nothing verified while something failed — `reason` is `deadline`,
    `timeout`, `network`, `rate_limited` (LRCLIB 401/403/429 or its shared pause), `lrclib_paused`, `lrclib_error`,
    `source_unavailable` (the selected source's search raised), `internal`, or `busy` (no free search slot).
    `deadline` also when discovery itself answers only once the deadline has passed — even with no candidates, that
    is never a `200 []`.
- A signed source (`am`, `dz`, `qb`, `td`) whose own search raised a typed failure answers that failure exactly as
  `/api/search` does (`errors.ProviderFailure.body()`, its own HTTP status, `no-store`).

Partial trouble with at least one verified song is still a 200 with the songs that verified.

## How a song gets in

1. **Discovery** — `ytmusic.search(q, 5)` (YouTube Music songs; the existing client, its lock and timeouts). LRCLIB
   is never searched by the phrase: per https://lrclib.net/docs its `/api/search` `q` "Search for keyword present
   in ANY fields (track's title, artist name or album name)" — metadata, not lyric text.
2. **Verification** (per candidate) — the lyrics text comes from, in order:
   - this module's own memory of an earlier definitive LRCLIB answer for that YouTube id (1 h, 256 ids);
   - the lyrics cache (`lyrics.json`), **read only**, when its entry for that id already answers without a lookup
     (a fresh hit or pin — any provider's text — or a fresh miss, which counts as "no lyrics");
   - LRCLIB by the candidate's signature: `/api/get` (`track_name`, first artist, `album_name`, `duration`), then
     `/api/search` by `track_name` (brackets / feat. dropped) + `artist_name`. A record counts only when it is
     the very same song: `matching.norm_title` and `matching.norm_artist` (first artist) **equal** to the
     candidate's (so `Lover` never verifies `Love`, `Tailor Swift` never `Taylor Swift`), the catalog matcher's
     strict version words (live, remix, …) the same, length within 5 s when both are known.
   The phrase must appear as **whole, contiguous words** in the plain or synced text: NFKC, case-folded, accents
   dropped on Latin letters only (Devanagari vowel signs, kana dakuten, Cyrillic й keep their meaning), apostrophes
   removed (`don’t` = `dont`), any other non-letter/digit/mark a separator, LRC stamps / word tags / leading
   `[Section]` tags dropped; a phrase may span a line break. Instrumental, missing, or phrase-less → left out.
   The lyrics chain itself (25 s over four sources) is never run from here, and nothing is written to the lyrics
   cache. LRCLIB's 10-minute pause after 401/403/429 is shared with the chain.
3. **Mapping** — `source=yt`: the YouTube Music track as is. Any other source: that source's own `search(title +
   first artist, 5)`; a result must carry a canonical id of that very source, the **same** normalised title and
   first artist as the verified song (as for LRCLIB above), and pass the catalog matcher's rules
   (`catalog_matching.acceptable` + title floor + raw score ≥ 0.45). If another acceptable result with a
   **different canonical id** ranks within 0.05 of the best, the song is **ambiguous and left out** — also when
   both share title, artist and length (which id is the song can't be told). The same canonical id listed twice is
   one result. No result → left out. The selected source is never silently replaced by YouTube.

## Bounds

- Verification + mapping jobs run on one fixed 2-thread pool for the whole process; discovery on its own 2-thread
  pool. Threads never accumulate.
- At most 2 searches hold work at once. A search's slot is released only when every job it started has finished or
  was cancelled (not when its answer is sent), so slow upstreams can't stack work behind answered requests. A third
  concurrent search gets `503 busy` at once.
- The answer waits at most 7.5 s (8 s budget minus 0.5 s margin). The deadline is checked after discovery and
  before each job is submitted: nothing is scheduled after it. At the deadline, unstarted jobs are cancelled; a
  running job checks the deadline before each step and each LRCLIB request's timeout is `min(8 s, time left)`;
  LRCLIB's one 5xx retry happens only with time left. A job already inside a YouTube Music or selected-source call
  finishes within that client's own timeout and its result is dropped.

## Rollout (prepared, not performed)

Compatible inputs — nothing new to configure:

| input | value |
|-------|-------|
| code | this branch's commit on top of `0800e70ca817fb39496a96f28a4fd7d771e8eb91` |
| dependencies | none added (`requirements.txt` unchanged) |
| environment | none added; needs the existing defaults `REEF_YTMUSIC=1` and `lrclib` in `lyrics_providers` (default `["lrclib", "youtube", "betterlyrics"]`); a missing `source` uses `REEF_DEFAULT_SOURCE` / the `default_source` setting |
| settings / cache files | unchanged formats; `lyrics.json` is only read |
| clients | additive route; existing `/api/search*` and `/api/lyrics*` behave as before |

Procedure, once the change is accepted and merged by the owner (the normal update path in `HANDOFF.md`,
"Updating the phone after changing code"):

1. On the phone, in Termux: `bash ~/reef/termux/update.sh --log /sdcard/navidrome_setup/update.log`; expect
   `UPDATE_OK <sha>` with the merged commit (it rolls back by itself on a failed health check).
2. Smoke checks from a tailnet machine (`REEF=http://<phone tailscale ip>:5274`):
   - `curl -s "$REEF/api/search/lyrics?q=never+gonna+give+you+up&source=yt"` → 200 JSON array (Track objects);
   - `curl -s -o /dev/null -w '%{http_code}\n' "$REEF/api/search/lyrics?q=two+words&source=yt"` → `400`;
   - `curl -s "$REEF/api/search/lyrics?q=never+gonna+give+you+up"` → 200 array of the default source's ids (no
     `source`);
   - `curl -s -o /dev/null -w '%{http_code}\n' "$REEF/api/search/lyrics?q=never+gonna+give&source=zz"` → `400`;
   - `curl -s -w '\n%{time_total}\n' "$REEF/api/search/lyrics?q=never+gonna+give+you+up&source=<another enabled key>"`
     → 200 array of that source's ids (or `[]`), `time_total` < 8;
   - `curl -s "$REEF/api/search?q=never+gonna&src=yt"` → unchanged ordinary results.
3. Rollback: `update.sh` restores the previous commit on a failed check; otherwise check out the previous commit the
   same way. No data migration either direction.

## Limits

- Discovery quality is YouTube Music's: a song it doesn't surface for the phrase can't be found; at most 5 candidates.
- Phrases in scripts written without spaces (Chinese, Japanese, Thai) are one "word" per run of letters, so they
  need spaces or punctuation between 3+ parts to be accepted.
- Verification needs LRCLIB (or a fresh lyrics-cache entry): songs LRCLIB lacks, or files under another title /
  artist, are left out rather than guessed.
- Mapping uses the selected source's normal search (one call per verified song); a source whose search is slow can
  make the answer a retryable `deadline`.
