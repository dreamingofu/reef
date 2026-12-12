# Spotify artwork lookup (`GET /api/artwork/spotify`)

Spotify's art for one track (its album cover), album (its cover) or artist (their portrait), found by name for
things that came from any provider. Implemented by `SpotifyCatalog.artwork` in `sources/spotify_catalog.py` over the
same anonymous web-player session as the Spotify catalog source (`docs/sources/spotify_catalog.md`); the route is
`spotify_artwork_api.py`, registered on the app behind its usual guards. The answer is metadata and URLs only:
Reef never fetches, proxies or stores the image, and no credential, token or user data is read or persisted.

## Request

```
GET /api/artwork/spotify?kind=track|album|artist&title=NAME&artist=ARTIST&album=OPTIONAL&duration=OPTIONAL_SECONDS&id=OPTIONAL_SPOTIFY_ID
```

| parameter  | rule |
|------------|------|
| `kind`     | `track`, `album` or `artist` |
| `title`    | required, 1–200 characters after whitespace is collapsed; for `artist` it is the artist's name |
| `artist`   | required for `track` and `album` (1–200); ignored for `artist` |
| `album`    | optional, ≤ 200; narrows tracks only (checked for every kind) |
| `duration` | optional whole seconds 1–86400 (ASCII digits); narrows tracks only (checked for every kind) |
| `id`       | optional, a known Spotify id **of `kind`** (22 base-62 characters). Never a YouTube `UC…` / `MPRE…` id |

## Answers (all `Cache-Control: no-store`)

- **200** exactly `{provider: "spotify", kind, id, title, artist, image_url, spotify_url}`. `title` / `artist` are
  Spotify's names (≤ 200 characters; `artist` is the full credit, `, `-joined). `image_url` always fully matches
  `https://i.scdn.co/image/<40 lowercase hex>` (no port, user info, query or fragment); covers are given at the
  largest size code. `spotify_url` is built only from the validated id: `https://open.spotify.com/<kind>/<id>`.
- **400** `{error: "invalid_request", message}`: nothing is asked of Spotify.
- **404** `{error: "no_match", message}`: no confident match (none, ambiguous, mismatched, or no usable image). The
  app keeps its own art.
- **503** `{error, message}`: `spotify_off` (the `spotify_web` setting is absent or false: nothing is asked and
  nothing cached is served), `spotify_unavailable` (Spotify can't be asked, timed out, answered something unusable,
  or `clear` ran / it was turned off while asking), `busy` (with `Retry-After: 5`, see below).

Example (live, 2026-10-25):

```json
{"provider": "spotify", "kind": "artist", "id": "0gxyHStUsqpMadRV0Di1Qt", "title": "Rick Astley",
 "artist": "Rick Astley", "image_url": "https://i.scdn.co/image/ab6761610000e5eb854861dff9a24a1ed3dfdc7d",
 "spotify_url": "https://open.spotify.com/artist/0gxyHStUsqpMadRV0Di1Qt"}
```

## Upstream

One request per lookup that isn't cached: a `searchDesktop` query (limit 10; term `title artist`, or the name for
an artist), or for a known track id one `getTrack` query (its answer must name that id by `id` and `uri`, else 503
and nothing is kept). A known album / artist id must be among the one search's results. The catalog's existing
HTTP rules apply (hosts, redirects, timeouts, body cap, retries, one token refresh). Shapes read:

- tracks: `searchV2.tracksV2.items[].item.data` (or `tracks.items`), with `albumOfTrack.coverArt`;
- albums: `searchV2.albumsV2.items[].data` (or `albums.items`), with `coverArt`;
- artists: `searchV2.artists.items[].data`, portrait only from `visuals.avatarImage` (an image with the album-cover
  code `ab67616d` is never answered as a portrait).

Every id must be 22 base-62 characters and agree with its `spotify:<kind>:<id>` uri.

## Matching

Text is compared after NFKC, case folding and whitespace collapsing (accents and punctuation are kept). Only these
display-only differences are dropped:

- titles: one trailing `(Official Audio)`, `(Official Video)`, `(Official Music Video)` (also in `[...]` or after
  ` - `);
- artists: a trailing ` - Topic` (YouTube's auto-generated channels).

Everything else is identity: `feat.` / `with` groups, Live, Remix, Remaster, Edit, Version, Acoustic… must be the
same on both sides. A candidate is kept when its title is the same and the requested artist is its whole credit, its
first artist, or exactly its set of artists (the request split on `,` `&` `;` ` feat. ` ` ft. `). An artist is kept
on the same name. For tracks, `album` must then be the same album name and `duration` within 3 s of Spotify's.

One candidate left is the match. Several are a match only when they are one recording / release listed twice: the
same id, or (tracks) the same title, credit, album name, explicit flag, image and duration within 1 s, (albums) the
same title, credit and image. Namesake artists with different ids are always ambiguous. Ambiguity or a kept
candidate without a valid image is a 404.

## Bounds, caches and races

- Matches are cached 6 h and misses 10 min (512 each), keyed by the normalized request. Failures are not cached.
- One lookup per key is asked at a time: identical requests wait on it (at most 8 at once, each for at most the
  request deadline + 5 s; one that answers or gives up frees its place);
  at most 2 artwork lookups ask Spotify at once. Anything beyond answers `busy` at once; nothing is queued, and no
  lock is held while asking.
- Off is checked before any cache is read. A lookup's answer is published (cached and served) only when the source
  is still on and `clear` hasn't run since it started; otherwise it answers 503. In-flight lookups are keyed by the
  clear epoch, so a request after `clear` never joins one from before. `clear` empties the artwork caches.
- The artwork path does not touch the catalog's song / search caches, settings, the source list or playback.
