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
| In-flight downloads | `ArtworkLoader.fetches` | server + effective URL | one per key and epoch, shared by all sizes; 6 at once |
| Bytes on their way to disk | `ArtworkLoader.unwritten` | disk entry name | 24 MiB; past that a cover shows but isn't kept |
| Encoded bytes on disk | `ArtworkDiskCache` (actor) | SHA-256 of `reef-artwork-v1`, server, URL | 1000 entries, 365 days from store, 150 MiB high-water trimmed to 120 MiB, 8 MiB per entry |
| Choices (Spotify matches, artist photos) | `ArtworkIndex`, in `Application Support/ReefArtworkChoices` | digest of what they are about, one file per server and kind | 512 matches for 7 days, 500 artists for 180 days |

Downloads are capped at 8 MiB (`HTTPTransport.artworkData`): `URLSessionTransport` streams the body, refuses a
declared or actual length over the cap and cancels the URLSession task at once; canned transports check after the
fact. Only bytes ImageIO reads as one complete image (PNG/JPEG/GIF/WebP end markers checked, at most 40 MP) are
kept. A `Cache-Control: no-store` answer is shown but never written to disk.

## Order and speed

- **Publishing**: a decoded image is handed to its views at once. The disk write runs afterwards, off the main actor;
  until it lands, another size of the same cover decodes from the bytes in memory, so there is still one download per
  URL. Disk reads (`ArtworkDiskCache.data(named:)`) run beside writes: a cover on disk never waits for another's `fsync`.
- **Queue** (`ArtworkPriority`): views go first, oldest first, at most 6 downloads at once. Guesses (loading ahead) start
  only while fewer than 2 downloads run and no view waits, and at most 32 wait. A view asking for a queued guess
  promotes it. A queued download whose last caller was cancelled (the row scrolled away, the page closed) is dropped and
  never sent; one already running finishes for the cache. A server change drops the old server's queue.
- **Loading ahead** (`ArtworkPreload`, `ArtworkView(upcoming:)`): 200 ms after a view settles, what will probably show
  next loads through the same loader and resolver, one item at a time per view, and stops when the view leaves: the
  next 6 songs of a list or Library grid, the next 3 cards of a shelf, the page art of a card row, and from the mini
  player the full player's cover of this song plus the next song's. Each item loads only what a fresh view would show
  (the artist's photo, else Spotify's art, else the cover), so a guess costs one download.

## Sizes

`ArtworkView` measures its side (`onGeometryChange`) times `displayScale` and rounds up to a step (64, 128, 192,
256, 384, 512, 768, 1024, 1536 px). Decoding is an ImageIO thumbnail (`CGImageSourceCreateThumbnailAtIndex`, never
enlarged) in an `@concurrent` function, off the main actor; there is no `UIImage(data:)`. A request is served from
memory by the same or a larger step only; a larger step decodes again from the shared download or the disk copy. A
view with nothing to show yet takes a smaller copy of the same art from memory (`ArtworkLoader.preview`: the row's cover
in the player, also across `/api/art` sizes) until its own size arrives. Re-measuring the same cover keeps the current
image until the new size arrives. The lock screen uses 600 px (step 768).

The server sends `/api/art` up to 128 px itself, from its own memory (`app.ART_TINY`), and answers anything larger with
a redirect to the source: a second request to another host. So a view that needs at most 128 px (the mini player:
36-40 pt, 108-120 px at 3x) asks this server's `/api/art` and `/api/cover` for 128 instead of 160, unless the 160 copy is
already in memory or on disk. A 48 pt row needs 144 px at 3x and keeps 160: 128 would blur it. Other sizes
(`ArtworkSize` 160/320/600) are sent as they are and clamped by the server. Serving rows without the redirect needs the
server's limit raised to 160; nothing in the app can do it without losing sharpness. Two provider layouts are asked for larger when the view needs more
pixels than the URL holds, only for an exact https host/path with no port, user, query or fragment:

- Spotify `https://i.scdn.co/image/ab67616d00001e02<24 hex>` (300 px, what the server's Spotify `thumb` holds) becomes
  `ab67616d0000b273…` (640 px) above 300 px.
- Deezer `https://cdn-images.dzcdn.net/images/cover/<32 hex>/WxH-…jpg` under 1000 px becomes `1000x1000`; 1000 px or
  more is never touched (the server already asks Deezer for 1400 px, so this is a guard, not the usual path).

Any other URL (signed, with a query, other hosts, Reef's own routes) is fetched exactly as given.

## Server changes

The namespace is the selected server's base URL (scheme, host, port, path). `AppDependencies.serverDidChange` calls
`ArtworkLoader.serverDidChange`, which advances `epoch` every time (A → B → A included) and forgets memory and
in-flight maps. A download still running for the old epoch finishes (its bytes are stored under the old server's key,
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
eviction removes the oldest stored entries. No index, URL or token is written with the covers. A cover that no longer
decodes removes only its own entry and is fetched again; any file-system failure is a miss. Fixtures and the
unit-test host use no disk cache; tests give loaders their own folders, limits and clock.

`ReefArtworkChoices` is a second folder under the same rules (16 files, 1 MiB each) holding the two small indexes below.
Rows and file names are SHA-256 digests (server, kind and names included), so no server, song, album, artist or search is
readable; a row holds only its value (a Spotify kind, id and image URL, or an artist photo URL) and when it was written.
A file that is too big, of another version or malformed is read as empty; every row is validated again by the rules of
its answer, and one that is expired or from the future is dropped. Changes are written together after 2 s and when the
app leaves the foreground; a server switched back to before its write landed sees the latest rows, not the file.

## Artist photos

An artist's photo is chosen once and kept (`ArtistPhotos`, by `UC…` page id, per server): the first photo a card showed,
then the artist page's own, which stays whatever URL the server offers later. It is recorded under the id the page was
asked for and the channel id the server names (`channel_id`; a "Topic" id is the same artist). Every surface that knows
the id takes it: the artist page, search and Home cards, related artists, Home's top artists and Library's artists. A
photo by id comes before any lookup by name, so those artists no longer take Spotify's portrait; an artist with no photo
known by id (a name only, or a Library or Home tile whose page was never seen) still shows Spotify's, else a song's
cover. A choice is recorded only once its image decoded. If it fails to load, the offered one shows; it replaces
the choice only when the host answered 404 or 410, so a dropped connection never changes an artist's photo. A photo learned while another picture of the artist shows counts from the next view.

## Tests

`ReefTests/ArtworkCacheTests.swift` covers decoded dimensions and cost per size, memory count/byte bounds, one
download for many views and sizes (with cancelled views), refused partial/non-image/oversized bytes and non-http or
credentialed URLs, the provider URL table, offline reuse across a recreated loader, corrupt-entry recovery, no-store,
age/count/byte eviction, private modes, link/FIFO/hard-link entries and a swapped folder, the A → B → A late answer,
keeping the current cover while resizing, the lock-screen epoch guard and the streaming cap cancelling the URLSession
task. `ArtworkSpeedTests.swift` covers showing before the disk write, reading beside a write, the download bound, order,
promotion and dropping, server sizes and previews, holding a cover and never swapping one (views and lock screen), guess
and view lookups, matches across launches (privacy, server, lifetime, background check, off, bounds, edited files),
artist photos (one choice everywhere, relaunch, aliases, a dead URL) and loading ahead.
`MutationOrderingTests` and `LyricsAndArtworkTests` keep the earlier URL-change and lock-screen guards.

## Spotify artwork

Songs, albums and artists may show Spotify's art instead of the server's cover. The server decides the match
(`GET /api/artwork/spotify?kind=&title=&artist=&album=&duration=&id=`, exact normalized names, ambiguous means
none); the app only asks, checks the answer and fetches the image like any other cover.

- **Identity** (`ArtworkIdentity`): built from metadata that means what it says. Songs: title, artist line, album,
  whole seconds, and the Spotify id only for an `sp:<22 base62>` track. Albums: `AlbumPage.title/artist`,
  `RecentAlbum.name/artist`, a search card's `artists` credits, an artist page's release with that page's name
  passed in, and a home card's subtitle only when it is not a bare year (`ytmusic._card` puts the year there when
  there are no artists). Artists: the card title, `ArtistPage.name`, `Related.name`, `LibraryArtist.name`,
  `TopArtist.name`, each only while no photo of them is known by page id (see Artist photos). Playlists, moods, mixes, local playlist covers and the Liked/Kept tiles never ask. A name
  longer than the server's 200 code points (after collapsing spaces) or a length over a day is no identity: a
  shortened name would be another name.
- **Answer** (`SpotifyArtworkMatch`): exactly `{provider: "spotify", kind, id, title, artist, image_url,
  spotify_url}`; the image must be `https://i.scdn.co/image/<40 lowercase hex>` with no query, fragment, port or
  credentials, the link exactly `https://open.spotify.com/<kind>/<id>`, the kind (and id, when sent) the asked one.
  Anything else is no match. 404 `no_match` and 400 are misses; any other 404 means a server from before the route.
- **Resolver** (`SpotifyArtworkResolver`, one per app, `\.artworkResolver`): 512 answers, misses in memory for 10 min,
  matches for 7 days and across launches (`ArtworkIndex`, per server). A match older than 30 min still shows, and using
  it asks again in the background: a miss forgets it, `spotify_off` erases all of the server's. One request per identity however many views ask; a view that leaves resumes at once and never
  cancels or retires the shared request; a queued request nobody waits for is dropped. At most 2 requests run (the
  server's own cap) and 64 identities wait or run; past that a view keeps its cover. Guesses and background checks run one at a time when nothing
  else does, at most 16, and give their place to a view. `busy` pauses new lookups for
  its `Retry-After`, `spotify_unavailable` and transport failures for 30 s, a server without the route for 10 min; none
  of these forget anything. `spotify_off`, a source list without `sp` (`SourceCatalog.sourcesDidChange`) and every
  server change advance `epoch` and forget everything (the first two also on disk); after `spotify_off` nothing is asked until the list allows
  Spotify again or 10 min pass, so a reload can't loop.
- **Views** (`ArtworkView`, `ArtworkSlot`, `ArtworkRace`, `NowPlayingArtwork`): what shows is settled once per view and
  then only gets sharper. Known Spotify art in memory shows at once, else a cover in memory. With neither, the server's
  cover and the Spotify lookup + image load side by side and the first one ready shows. Only a match known already (its
  image may be a moment away on disk) holds a cover back, until 75 ms after the view asked (`ArtworkRace.grace`); with no
  match known a ready cover shows at once. So a song's first view usually shows the server's cover. Spotify art that arrives after the cover showed is not
  swapped in: it waits in the caches, so the next view of the song has it from the start, and a view that keeps its
  state off screen (a Home card, another tab) takes it there (`ArtworkSlot.wentOffScreen`). Every answer counts only if the
  request, the loader epoch and the resolver epoch are still the ones it started with; a miss, an error or an image that
  doesn't decode leaves the cover. Spotify art on screen gives way to the cover only when it stops counting (Spotify
  off, server changed, no match any more). The image goes through `ArtworkLoader` (same memory/disk budgets, no-store,
  size steps). The lock screen follows the same choice: `NowPlayingSnapshot.artworkIdentity`, and `SystemNowPlaying`
  republishes when the resolver's epoch moves.
- **No caption**: no words say where the art came from, on screen or to VoiceOver (the owner's decision, 2026-12-12).
  Pages and Now Playing lay out the same whichever art shows. Nothing is drawn on Spotify art. Rows, cards, the mini
  player and the queue show the Spotify mark (`source-logo-sp`) beside their text, except in Home's own content, and
  offer a plain "Open in Spotify" item in their context menu and as a VoiceOver action; Now Playing has it in its menu.
  Library song tiles move their play mark and menu off the art while it is Spotify's. Nothing says the audio comes from
  Spotify; the matched-audio line is unchanged.

`ReefTests/SpotifyArtworkTests.swift` covers the request and strict answer, each status and 503 reason, identity
rules and length limits, the resolver (sharing, kept answers and their lifetimes, the 2/64 bounds, busy not discarding a concurrent
match, `spotify_off` without a loop, an old server's late answer, a cancelled waiter, the source gate) and the views
(a shown cover staying and Spotify art in the next view, decode failure / miss / offline keeping the cover, a slow cover never holding back or
replacing Spotify art, art arriving after Spotify stopped counting, a replaced request, Spotify art returning on a
fresh show after an `off` pause, no image request once the server / Spotify / task moved on during the lookup, an
already-cancelled show, the lock screen).
`ReefUITests/SpotifyArtworkUITests.swift` runs the fixture app with `-ReefUITestSpotifyArtwork`
(`SpotifyArtworkFixtureTransport`, distinct image colours) and without it (no route: every cover stays). It tells the art
by its colour, and checks that nothing on those screens, menu included, says "Artwork from Spotify".
