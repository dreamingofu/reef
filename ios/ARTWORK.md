# Artwork loading and caching

Every cover in the app (Home, Search, Library, album/artist/playlist pages, mini player, Now Playing, queue,
lock screen) goes through one `ArtworkView` (or `NowPlayingArtwork`) and the app-lifetime `ArtworkLoader`
created in `AppDependencies`. URLs come from the existing typed sources only: `ReefAPI.artworkURL` (`/api/art`),
`ReefAPI.coverURL` (`/api/cover`) and the `thumb` URLs the server's DTOs carry. The server already chooses the
cover (kept/scanned Navidrome art first, then the source's art) and its size; the app adds no feed or provider.

## Layers

| Layer | Where | Key | Bounds |
| --- | --- | --- | --- |
| Decoded images | `ArtworkLoader` memory, LRU | server + effective URL + pixel step | 200 images, 32 MiB (`bytesPerRow * height`) |
| In-flight decodes | `ArtworkLoader.decodes` | same as above | one per key and epoch |
| In-flight downloads | `ArtworkLoader.fetches` | server + effective URL | one per key and epoch, shared by all sizes |
| Encoded bytes on disk | `ArtworkDiskCache` (actor) | SHA-256 of `reef-artwork-v1`, server, URL | 1000 entries, 365 days from store, 150 MiB high-water trimmed to 120 MiB, 8 MiB per entry |

Downloads are capped at 8 MiB (`HTTPTransport.artworkData`): `URLSessionTransport` streams the body, refuses a
declared or actual length over the cap and cancels the URLSession task at once; canned transports check after the
fact. Only bytes ImageIO reads as one complete image (PNG/JPEG/GIF/WebP end markers checked, at most 40 MP) are
kept. A `Cache-Control: no-store` answer is shown but never written to disk.

## Sizes

`ArtworkView` measures its side (`onGeometryChange`) times `displayScale` and rounds up to a step (64, 128, 192,
256, 384, 512, 768, 1024, 1536 px). Decoding is an ImageIO thumbnail (`CGImageSourceCreateThumbnailAtIndex`, never
enlarged) in an `@concurrent` function, off the main actor; there is no `UIImage(data:)`. A request is served from
memory by the same or a larger step only, so a small image never stands in for a large one; a larger step decodes
again from the shared download or the disk copy. Re-measuring the same cover keeps the current image until the new
size arrives. The lock screen uses 600 px (step 768).

The `/api/art` and `/api/cover` size parameters (`ArtworkSize` 160/320/600) are left as they are; the server clamps
them and redirects larger art to the source. Two provider layouts are asked for larger when the view needs more
pixels than the URL holds, only for an exact https host/path with no port, user, query or fragment:

- Spotify `https://i.scdn.co/image/ab67616d00001e02<24 hex>` (300 px, what the server's Spotify `thumb` holds) becomes
  `ab67616d0000b273…` (640 px) above 300 px.
- Deezer `https://cdn-images.dzcdn.net/images/cover/<32 hex>/WxH-…jpg` under 1000 px becomes `1000x1000`; 1000 px or
  more is never touched (the server already asks Deezer for 1400 px, so this is a guard, not the usual path).

Any other URL (signed, with a query, other hosts, Reef's own routes) is fetched exactly as given.

## Server changes

The namespace is the selected server's base URL (scheme, host, port, path). `AppDependencies.serverDidChange` calls
`ArtworkLoader.serverDidChange`, which advances `epoch` every time (A → B → A included) and forgets memory and
in-flight maps. A load still running for the old epoch finishes (its bytes are stored under the old server's key,
which is correct for that server) but never fills the new epoch's memory. `ArtworkSlot` keeps its request counter
and cancellation check and also compares the epoch it started in; `NowPlayingArtwork` keeps its URL/cancel guard
and does the same. `ArtworkView` reloads when the epoch changes, so the same remote URL on another server never
shows the other server's answer. A server's disk entries are reused when the app returns to it.

## Disk safety

`ArtworkDiskCache` lives in `Application Support/ReefArtwork` (mode 0700, excluded from backup, protection
`completeUntilFirstUserAuthentication`). The folder is opened once with `O_DIRECTORY | O_NOFOLLOW` and owner-checked;
every entry operation goes through that descriptor (`openat`, `fstatat`, `renameat`, `unlinkat`), so swapping the
folder for a link afterwards changes nothing. Only names of the form `<64 hex>.art` (and its own `.tmp-<UUID>`
leftovers) are read or removed; an entry must be a regular file with one link, opened with `O_NOFOLLOW |
O_NONBLOCK`, and no bigger than the entry cap. Writes go to a fresh `0600` temporary file (`O_EXCL`), are stamped
with the cache clock, synced and renamed into place. Age counts from the store (reads never touch the file), and
eviction removes the oldest stored entries. No index, URL or token is written anywhere. A cover that no longer
decodes removes only its own entry and is fetched again; any file-system failure is a miss. Fixtures and the
unit-test host use no disk cache; tests give loaders their own folders, limits and clock.

## Tests

`ReefTests/ArtworkCacheTests.swift` covers decoded dimensions and cost per size, memory count/byte bounds, one
download for many views and sizes (with cancelled views), refused partial/non-image/oversized bytes and non-http or
credentialed URLs, the provider URL table, offline reuse across a recreated loader, corrupt-entry recovery, no-store,
age/count/byte eviction, private modes, link/FIFO/hard-link entries and a swapped folder, the A → B → A late answer,
keeping the current cover while resizing, the lock-screen epoch guard and the streaming cap cancelling the URLSession
task. `MutationOrderingTests` and `LyricsAndArtworkTests` keep the earlier URL-change and lock-screen guards.

## Spotify artwork

Songs, albums and artists may show Spotify's art instead of the server's cover. The server decides the match
(`GET /api/artwork/spotify?kind=&title=&artist=&album=&duration=&id=`, exact normalized names, ambiguous means
none); the app only asks, checks the answer and fetches the image like any other cover.

- **Identity** (`ArtworkIdentity`): built from metadata that means what it says. Songs: title, artist line, album,
  whole seconds, and the Spotify id only for an `sp:<22 base62>` track. Albums: `AlbumPage.title/artist`,
  `RecentAlbum.name/artist`, a search card's `artists` credits, an artist page's release with that page's name
  passed in, and a home card's subtitle only when it is not a bare year (`ytmusic._card` puts the year there when
  there are no artists). Artists: the card title, `ArtistPage.name`, `Related.name`, `LibraryArtist.name`,
  `TopArtist.name`. Playlists, moods, mixes, local playlist covers and the Liked/Kept tiles never ask. A name
  longer than the server's 200 code points (after collapsing spaces) or a length over a day is no identity: a
  shortened name would be another name.
- **Answer** (`SpotifyArtworkMatch`): exactly `{provider: "spotify", kind, id, title, artist, image_url,
  spotify_url}`; the image must be `https://i.scdn.co/image/<40 lowercase hex>` with no query, fragment, port or
  credentials, the link exactly `https://open.spotify.com/<kind>/<id>`, the kind (and id, when sent) the asked one.
  Anything else is no match. 404 `no_match` and 400 are misses; any other 404 means a server from before the route.
- **Resolver** (`SpotifyArtworkResolver`, one per app, `\.artworkResolver`): memory only, 512 answers (matches 30
  min, misses 10 min). One request per identity however many views ask; a view that leaves resumes at once and never
  cancels or retires the shared request; a queued request nobody waits for is dropped. At most 2 requests run (the
  server's own cap) and 64 identities wait or run; past that a view keeps its cover. `busy` pauses new lookups for
  its `Retry-After`, `spotify_unavailable` and transport failures for 30 s, a server without the route for 10 min; none
  of these forget anything. `spotify_off`, a source list without `sp` (`SourceCatalog.sourcesDidChange`) and every
  server change advance `epoch` and forget everything; after `spotify_off` nothing is asked until the list allows
  Spotify again or 10 min pass, so a reload can't loop.
- **Views** (`ArtworkView(url:identity:provenance:)`, `ArtworkSlot`, `NowPlayingArtwork`): the server's cover and the
  Spotify lookup + image load side by side. Spotify art shows only once its image decoded, and only if the request,
  the loader epoch and the resolver epoch are still the ones it started with (checked on the main actor before
  the cover load, before the Spotify image load and after each; an already-cancelled show does nothing); a late
  cover never replaces it; a miss, an error or an image that doesn't decode leaves the cover; a known match whose
  image is in memory shows at once. The image goes through `ArtworkLoader` (same memory/disk budgets, no-store,
  size steps). The lock screen follows: `NowPlayingSnapshot.artworkIdentity`, and `SystemNowPlaying` republishes when
  the resolver's epoch moves.
- **Attribution**: nothing is drawn on Spotify art. Album/artist pages and Now Playing show a 44 pt "Artwork from
  Spotify" link under the art to the matched entity (and Now Playing drops its fade and title overlap while Spotify
  art shows). Rows, cards, the mini player and the queue show the Spotify mark (`source-logo-sp`) beside their text,
  add "Artwork from Spotify" to their VoiceOver value with an "Open artwork in Spotify" action, and an "Artwork from
  Spotify › Open in Spotify" context-menu item. Library song tiles move their play mark and menu off the art while it
  is Spotify's. Nothing says the audio comes from Spotify; the matched-audio line is unchanged.

`ReefTests/SpotifyArtworkTests.swift` covers the request and strict answer, each status and 503 reason, identity
rules and length limits, the resolver (sharing, kept answers and their lifetimes, the 2/64 bounds, busy not discarding a concurrent
match, `spotify_off` without a loop, an old server's late answer, a cancelled waiter, the source gate) and the views
(cover then Spotify pixels, decode failure / miss / offline keeping the cover, a slow cover never holding back or
replacing Spotify art, art arriving after Spotify stopped counting, a replaced request, Spotify art returning on a
fresh show after an `off` pause, no image request once the server / Spotify / task moved on during the lookup, an
already-cancelled show, the lock screen).
`ReefUITests/SpotifyArtworkUITests.swift` runs the fixture app with `-ReefUITestSpotifyArtwork`
(`SpotifyArtworkFixtureTransport`, distinct image colours) and without it (no route: every cover stays).
