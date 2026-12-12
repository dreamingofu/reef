# Reef for iOS

SwiftUI app that streams from a Reef server with `AVPlayer`. Apple frameworks only; no generator: the committed
`Reef.xcodeproj` (file-system synchronized groups) builds directly. Release contract `RELEASE_PLAN.md`; current
status, evidence, signing / physical gates and update instructions `RELEASE_STATUS.md` (Ready = false).

- App `Reef`, bundle id `com.dreamingofu.reef`, version 1.0.0 (1), team `73ZXCGB2HV` (the owner's), iOS 26.0+,
  iPhone. The signing identity's subject OU is that team; the `JUGT636994` suffix in its common name is not a team ID.
- Swift 6 language mode, `SWIFT_STRICT_CONCURRENCY = complete`, Swift warnings are errors.
- Shared scheme `Reef`: app, `ReefTests` (Swift Testing, hosted), `ReefUITests` (XCTest).

## Layout

- `Reef/App`: `ReefApp` creates `AppDependencies` once: settings, the one `PlaybackController`, audio session,
  remote commands, and the app-wide stores (`LibraryModel` likes / kept / recent albums, `PlaylistStore`,
  `KeepJobsModel`, `SourceCatalog`, `ArtworkLoader`). `RootView` is a Home / Search / Library `TabView` (each tab a
  `BrowseStack` of typed `BrowseRoute`s), the tab-bar mini player, and the app's sheets (Now Playing, Settings,
  Add to Playlist). Changing the server stops playback, clears every store and restarts the tabs.
- `Reef/Networking`: `ReefAPI` over existing `app.py` routes only (home, sources, search / search all / link,
  album / artist / playlist / mood pages, radio, history, likes, local playlists, library recent albums, download,
  jobs, stream, art / cover). Strict typed models: `Track` (canonical `TrackID`, `pq:` placeholders, route metadata,
  `liked` / `kept` / `nd_id`, `Encodable` as `store.clean_track`), `HomeFeed` / `HomeShelf` (tracks, cards,
  artists, seeds, moods; unknown shelf kinds and card types are dropped, malformed known ones fail the answer),
  `BrowseCard`, page models, `SourceInfo`, `SearchAllResults`, `LinkResult`, `PlaylistSummary` / `PlaylistDetail`,
  `KeepJob`, `RecentAlbum`; `BrowseID` mirrors the server's id patterns. Errors carry the server's `{error, hint}`.
- `Reef/Playback`: the one `PlaybackController` over a `PlaybackQueue` of occurrences (the same song may be
  queued twice): remove / move / Play Next / Add to Queue, shuffle (upcoming only, original order restored with
  edits kept) and repeat off / all / one (Next still moves on). Import placeholders (`pq:`) are matched with
  `POST /api/match` before they play, in place; not found or a failed lookup stops with what to do, never skips.
  `StreamPolicy` (`/api/sources` + `/api/settings`, read only) streams a kept track's library copy (`nd_id`) when
  the server allows it, falls back to the canonical id once per selection, never streams a disabled source. The
  providers are YouTube, SoundCloud, Spotify and Apple Music (`TrackID.providers`), whatever else a server lists. The
  library is on when `/api/settings` says `library: {enabled: true}`, or, on an older server that sends no `library`,
  when `/api/sources` lists `nd`. A retired provider's song (`TrackID.retiredNames`) plays only its saved copy: `nd_id`,
  else its own id on a server that sends `library` (it answers that from the saved file); never on an older one.
  `PlaybackSession` saves queue / position / modes per server (`FileSessionStore`, atomic JSON in Application
  Support); launch and server switches restore paused without loading. `ListenRecord` / `ListenReporter` report
  `POST /api/listens` with the seconds actually heard (seeks fenced until the engine completes them, stalls /
  pauses / interruptions / retries excluded), one request per play at a time, to the server it played on;
  `/api/personal/*` only when `yt_personalize` and `ytmusic` are both on. Going to the background, Pause, an
  interruption or a lost output device reports the play so far (same entry) under background time (`BackgroundTaskRunning`, `SystemBackgroundTasks`) held until the reports on their
  way are answered, the time expires or the app is active again. Lock-screen art via `ArtworkLoader`.
- `Reef/Features/Lyrics`: `GET /api/lyrics/<id>` with title / artist / album / duration hints; LRC parsing,
  synced highlight with tap-to-seek, plain, instrumental, none, Retry; stale track / server answers dropped.
- `Reef/Features`: Home (shelves, mixes start radio), Browse (album / artist / playlist / mood / query pages),
  Search (source picker, YouTube filters, pasted links), Library (playlists with Edit / move / delete, keeps, kept
  and liked songs, Navidrome's newest albums), Keep (server-side keeps and their single poll), Settings, Player,
  Common (track row and its menu, cards, artwork, load / error states).
- `Reef/Support/Fixtures` (DEBUG only): `FixtureServer`, a throwaway server with state (likes, playlists, keeps)
  that answers and refuses like `app.py` and records every request, plus a silent engine, for
  `-ReefUITestFixtures` and unit tests.

## Server authority

Likes, playlists and keeps change only from the server's answer, guarded by the server (and playlist) the write
was made for; one write per playlist at a time. A write that may have happened without an answer (no response, 5xx,
unreadable answer) is never sent again: the list is reloaded and the listener told. Removing a playlist row sends
`?id=` (409 when the list changed elsewhere); a move whose answer differs from the expected order says so.

## Build and test

Use the agent-workflow wrappers (isolated DerivedData, simulator locked during tests):

    cd ios
    agent-workflow xcode build -project Reef.xcodeproj -scheme Reef -configuration Debug \
      -destination 'platform=iOS Simulator,id=<SIMULATOR_UDID>'
    agent-workflow xcode test -project Reef.xcodeproj -scheme Reef \
      -destination 'platform=iOS Simulator,id=<SIMULATOR_UDID>'
    agent-workflow xcode build -project Reef.xcodeproj -scheme Reef -configuration Release \
      -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO

The UI tests launch the app with `-ReefUITestFixtures`: no network, no real library, a throwaway defaults domain,
a scratch session folder and a fresh `FixtureServer` per launch (queries `slow`, `broken` and `flaky` show loading /
error states; `-ReefUITestKeepSession` keeps the previous launch's session to test restoring;
`-ReefUITestDeleteFails` makes the first kept-copy delete fail like a server I/O error). The unit tests' host
app never reads or writes saved sessions.

## Release scripts (`scripts/`, Apple tools and Python stdlib only)

- `validate-release.sh [--allow-dirty] [--app APP --require-unsigned] [--build-log LOG]`: exact Xcode 26.6, source
  commit / uncommitted `ios/` policy, Release identity and settings (Swift 6 strict, optimized, no DEBUG or
  testability), exact ATS and background-audio plist, no packages; a built app (no fixtures, tests, debug dylibs,
  unsigned) and its build log (`-O`, no DEBUG). Read-only.
- `archive-unsigned.sh [--runner wrapper|raw] [--evidence PATH]... [--dry-run]`: the unsigned optimized Release
  archive of a clean commit into `~/.local/share/reef-native-ios/releases/<commit>/` with zip, `manifest.json` and
  `SHA256SUMS`; refuses an existing folder. Not an installable IPA.
- `ci-simulator.sh --runtime "iOS 26.5" --device-type "iPhone 17e"`: the explicit simulator UDID (found or created);
  fails on a missing runtime or an ambiguous name.
- `inspect-signing.sh --ipa|--app|--profile`: signature, team, signing certificate (existing identity only) and the
  provisioning profile's actual dates / devices. Read-only.
- `export-development.sh --profile REEF.mobileprovision [--dry-run]`: once a Reef development profile is installed,
  the manually signed archive + development IPA pinned to team `73ZXCGB2HV`, the existing identity and that profile
  (`Config/ExportOptions-Debugging.plist` template); never `-allowProvisioningUpdates`.
- `check-scripts.sh [--app RELEASE_APP]`: syntax, argument errors and tampered-input failures of all of the above.

CI: `.github/workflows/ios.yml` (macOS 26, exactly Xcode 26.6, explicit simulator UDID, unsigned; see
`RELEASE_STATUS.md`). Without the agent-workflow wrapper, use plain `xcodebuild` with `-derivedDataPath` as CI does.

## Opt-in probes

Skipped unless their environment variable is set (xcodebuild passes `TEST_RUNNER_<NAME>` to the tests as
`<NAME>`). They print `REEF_PROBE` / `REEF_ATS` lines into the test log.

    TEST_RUNNER_REEF_PROBE_STREAMS="aac=http://127.0.0.1:5399/api/stream/<id>,..." \
    TEST_RUNNER_REEF_PROBE_HTTP="tailnet=http://100.78.71.110:5274/api/health" \
    agent-workflow xcode test -project Reef.xcodeproj -scheme Reef \
      -destination 'platform=iOS Simulator,id=<SIMULATOR_UDID>' \
      -only-testing:ReefTests/MediaFormatProbeTests -only-testing:ReefTests/TransportSecurityProbeTests

A loopback probe server: `REEF_HOST=127.0.0.1 REEF_PORT=5399 REEF_TEST_AUDIO=<dir of generated files>` plus
scratch `REEF_HISTORY_FILE` / `REEF_TMP_DIR` / `REEF_LOG_DIR` / `REEF_MUSIC_DIR`; `testaudio.pick` maps each
11-character id to one file by SHA-1. Only loopback (synthetic) streams are copied for the PCM decode check.

## Transport security

Plain HTTP is allowed only to `100.78.71.110` (an exact `NSExceptionDomains` IP entry; verified in the iOS 26.5
simulator: no exception gives `-1022`, the entry gives HTTP 200 and AVFoundation loads; unlisted IPs and names
still get `-1022`). No arbitrary-loads, media or local-networking exceptions. Other servers need https; the
Server screen refuses an http address ATS would block.
