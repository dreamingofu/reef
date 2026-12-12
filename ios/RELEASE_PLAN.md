# Reef native iOS: private daily-use release contract

Owner intent, 2026-10-22. This file preserves the supplied release plan for fresh-context continuation.

## Locked decisions

- Native SwiftUI, daily listening first, system appearance; Apple frameworks only.
- Existing Android Reef server over Tailscale, default `http://100.78.71.110:5274`, editable in Settings.
- Online streaming only; no iPhone audio downloads or offline audio.
- Private development-signed IPA, existing identity/account; no new login, certificate purchase, billing or permission changes.
- Swift 6.2 requirements (installed Xcode 26.6 compiler is Swift 6.3.3; Swift 6 language mode), iOS 26 minimum, Xcode 26.6.
- App Reef, `com.dreamingofu.reef`, version 1.0.0, team `73ZXCGB2HV` (see owner amendment below).
- **Owner amendment, 2026-10-22:** the owner approved team `73ZXCGB2HV` (the owner's) and the required
  development certificate/profile. The existing Apple Development identity (SHA-1
  `4D2B26B4F98FB2A974080181572E3199DD595587`) already belongs to that team: its certificate subject is
  OU=73ZXCGB2HV, O=<owner>. The `JUGT636994` suffix in its common name is not a team ID, so the earlier
  `JUGT636994` team pin and the "No Account for Team JUGT636994" diagnosis were configuration errors. The same
  certificate and private key are reused unchanged; no new certificate. All other locked decisions stand.
- Initial physical iPhone SE (device ID redacted).
- Ready requires signed install, successful launch and real playback verification on that iPhone.
- Owner follow-up: **Continue software work; device later.** Physical gates stay deferred, never marked passed.

## Playback foundation and codec gate

One app-owned `@MainActor @Observable` controller; views/tabs/sheets never create or destroy player. Prove AVPlayer
streaming duration, seeking and transitions through existing endpoint. Early AAC/M4A, MP3, FLAC and kept Ogg Opus
checks. Configure playback audio session, background audio, lock-screen controls and metadata. Preserve intentional
Pause; interruption recovery, output-device removal and network failures explicit.

Codec incompatibility blocks release. If required, add opt-in `profile=ios`: select AAC/M4A for YouTube and MP3
transcoding via Navidrome. Default web behavior unchanged, format-specific caches separate, Range/206 preserved.
Foundation software probes decode AAC, MP3, FLAC and Ogg/MP4 Opus; WebM Opus unsupported. Physical support is unproven.
Do not change backend solely because the simulator's shared audio clock/output is broken for every format.

## Daily-listening experience

Native Home / Search / Library TabView; Settings via toolbar; persistent mini player opens Now Playing.

- Home shelves and album, artist, playlist detail screens.
- Text search, existing enabled-source selection, supported pasted links.
- Kept songs, likes, server playlists, recent library albums.
- Create, rename, delete playlists; add/remove/reorder tracks.
- Queue edit, play-next, shuffle, repeat, seeking, synchronized and plain lyrics.
- Keep action saves on Android, with native progress display.
- Artwork, native standard lists/navigation/sheets/controls, Dynamic Type, VoiceOver, Reduce Motion, light/dark,
  compact iPhone SE layout. Render and interact with actual app; source review alone is insufficient.

Excluded release one: advanced imports, manual match correction, backup/restore admin, analytics, widgets, CarPlay,
offline audio. Preserve existing library/settings; fixtures first; disposable live test playlists only.

## API, state and reliability

Typed ReefAPI, Track, HomeShelf, Playlist, PlaybackSession over existing JSON. Use existing search/browse/likes/
playlists/lyrics/keep-job/stream APIs, no backend rewrite, no Navidrome credentials embedded, retain access controls.
Canonical track IDs and source prefixes, library-preferred playback (`nd_id`), existing placeholder resolution.

- Reject malformed successful JSON; actionable connection/auth/source errors.
- Cancel obsolete searches and discard stale responses after track/selection/server changes.
- Queue/position/modes atomically persisted per server; cold launch restores paused. No automatic web queue import.
- Server remains authority for likes/playlists; no blind retries of non-idempotent writes.
- Preserve listen reporting and existing opt-in personalization; seeking counts no listening.
- Three playback retries only, 1/2/4-second delays, cancelled by Pause/track changes; no infinite skip loops.
- Endpoint-scoped networking configuration for current Tailscale server.

## Verification gates

Automated: API decode/malformed JSON/HTTP errors/stale races; queue/shuffle/repeat/session restoration/retry
cancellation/interruption; fixture playlist/like mutations; UI navigation/loading/errors/playlist/accessibility;
unsigned simulator build/tests in macOS CI pinned Xcode 26.6, explicit destination IDs.

Physical (deferred by owner, never substitute software evidence):

1. At least 50 Home/Search/Library transitions with no playback pause or source replacement.
2. 30 minutes locked/background playback, multiple automatic transitions.
3. Lock-screen play/pause/next/previous/seek and audio-route behavior.
4. Wi-Fi/cellular transition, Tailscale loss/reconnect, Android restart recovery.
5. Each enabled source and kept file format.
6. Server-backed likes/playlists consistent between native and web.

## Ownership and delivery

Child `~/orca/workspaces/reef/reef-native-ios`, branch `dreamingofu/reef-native-ios`, accepted base
`cde7dc91c68991453be5edfa1b7cefa06e4342e1`. Parent uncommitted handoff notes preserved. Claude writes bounded batches:
playback foundation, API/screens, reliability, release. Root Codex sole independent review/acceptance/integration
owner. One writer per checkout; no nested workflow/review loops. Fresh Claude contexts at safe milestones.

Use agent-workflow xcode build/test wrappers, explicit simulator IDs, device/resource locks. Root alone controls
simulator/desktop UI; no shared cursor/focus movement. Update existing HANDOFF.md at milestones and preserve proof.

After software acceptance, optimized signed archive and development IPA using existing identity/account. Record
actual provisioning expiration and renewal instructions. Verify signature; install/launch via agent-workflow
install-ios preserving data when physical gate resumes. Deliver IPA/archive/checksums/source commit/test evidence
and concise update instructions. Retain web fallback. No main merge, TestFlight, App Store, public site or backend
publication authorized by this release.
