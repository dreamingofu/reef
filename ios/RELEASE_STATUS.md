# Reef native iOS: release status and checklist

Contract: `ios/RELEASE_PLAN.md`. Status as of 2026-10-22. **Ready = false.** Software release one is complete and root-accepted: source `6b3108613634e8bb642f7923ab8847beb0b7ca3d`.
Development-signed source `43f21d26d4ed041896a4a05381ea51aab082d331` corrects the signing team without changing app/test code. Signed archive and IPA verified; archive app installed/launched on iPhone SE. Owner confirmed real audio, navigation continuity and lock-screen Pause/Play. 30-minute endurance test is in progress; other physical gates remain open. Historical optimized unsigned archive source `13c02edaaaf310a4de699edc2ab9fd1b5150953d` stays unchanged. The web app remains the fallback.

## Software status

| Area | Status | Proof |
| --- | --- | --- |
| Identity: Reef, `com.dreamingofu.reef`, 1.0.0 (1), team `73ZXCGB2HV`, iOS 26.0, iPhone | Done | `scripts/validate-release.sh` (project + built app) |
| Swift 6 language mode, strict concurrency, warnings as errors, Apple frameworks only, no packages | Done | `validate-release.sh`; Release build log (`-swift-version 6`, `-warnings-as-errors`) |
| One app-lifetime `PlaybackController`, `AVPlayer`, audio session, background audio, lock-screen controls and art | Done | unit tests; root SE renders |
| Retries 1/2/4 s (max 3), Pause / interruption / route loss, stale-load guards | Done | `PlaybackRegressionTests` |
| Home / Search / Library tabs, Settings sheet, mini player, Now Playing; album / artist / playlist / mood pages | Done | UI tests; root SE renders |
| Search with enabled sources, YouTube filters, pasted links | Done | `testSearchSourcesAndKeep`, unit tests |
| Kept songs, likes, server playlists, recent library albums (display only: the server has no album-track route) | Done | unit + UI tests |
| Playlists: create, rename, delete, add, remove (`?id=`), reorder | Done | `testPlaylistCreateRenameAddReorderRemoveDelete`, `MutationOrderingTests` |
| Queue: occurrences, remove, drag reorder, Play Next, Add to Queue, shuffle, repeat off / all / one, seek | Done | `QueueTests`; `testQueueEditingAndModesKeepTheOnePlayer` (swipe delete, **actual Edit-handle drag reorder**, current row and playback kept, tap plays the moved occurrence) |
| Lyrics: synced (LRC, offset, tap to seek), plain, instrumental, none, Retry | Done | `LyricsAndArtworkTests`, `testLyricsSyncedPlainAndMissing` |
| Keep on Android with progress | Done | unit + UI tests |
| Library-preferred playback (`nd_id`), enabled-source policy, placeholder match before streaming | Done | `PlaybackSourceTests`, `testImportedPlaceholdersAreMatchedBeforePlayingOrSayWhyNot` |
| Per-server session (queue, position, modes), cold launch restores paused | Done | `PlaybackSessionTests`, `testTheQueueComesBackPausedAfterARelaunch` |
| Listens: seconds actually heard, seek fence, per-play ordering, old-server isolation, opt-in personalisation | Done | `ListenTests` |
| Listen checkpoint under bounded background time (background, Pause, interruption, lost output device) | Done | `BackgroundCheckpointTests` (below) |
| Endpoint-scoped ATS (exact `100.78.71.110` only), background mode `audio` only | Done | `validate-release.sh` (source and built Info.plist) |
| Malformed JSON rejected, actionable errors, stale responses dropped, no blind write retries | Done | unit tests |
| Dynamic Type, VoiceOver labels, Reduce Motion, light / dark, compact SE layout | Done (rendered by root) | evidence below |
| macOS CI workflow | Written, **not run on GitHub** | `.github/workflows/ios.yml` |
| Optimized unsigned Release archive, manifest, checksums | Built once and root-verified | Delivery below; `verification.json`, `SHA256SUMS` |

### Listen checkpoint under background time

`ListenReporter.checkpoint(_:at:)` runs when the app goes to the background (`appDidEnterBackground`) and whenever
playback stops but the play has not ended (`pause()`, including from the lock screen, an interruption, or the
output device going away). It reports the play so far on the same `ListenRecord`, so a resumed play's later reports
update the same entry (id + `started_at`), and its final report carries the whole time. It asks
`BackgroundTaskRunning` for background time **before** the report starts, and holds it until every report on its way
or waiting has been answered (stored or failed). That includes a report that was already on its way when the checkpoint
had nothing new to say. The hold also ends when the system's time expires or when the app is active again
(`appDidBecomeActive`). Overlapping checkpoints share one hold, and each token ends exactly once (the hold is cleared
before the token is ended; an expiry for an older stretch is ignored; time that expires while it is being granted is
given back at once). Nothing is re-sent, audio is not activated, and the background modes are unchanged.
`SystemBackgroundTasks` adapts `UIApplication.beginBackgroundTask(withName:expirationHandler:)`.
`BackgroundCheckpointTests` covers the following deterministically: start before send, end after stored and after
failed, nothing to report, already in flight, coalesced plus final skip ordering, expiry with a late answer and a stale
expiry, expiry during the grant, foreground, no time granted, saturated waiting plays from two servers, Pause after
15 minutes of background listening with resume and the final total, interruption and lost output device on the same
play, and repeated Pause / background checkpoints coalescing with the final skip last.

### Release-one bounds (accepted, not blockers)

- Placeholders are matched only when they become current (no look-ahead). A not-found placeholder stops playback
  with a message and is never skipped automatically.
- The source policy refreshes at launch, on return to the foreground and on a server change, not in the middle of a
  session.
- There is no manual lyric correction (no offset nudge or pin) and no word-level timing.
- Without server revisions, replaying a confirmed write over an overlapping read can briefly mask another device's
  edit; the next refresh restores what the server holds.

## Automated tests

From `ios/` on worker simulator `74211886-9A61-4AAD-B3F7-36141E4C0B47` (iPhone 17e, iOS 26.5), Xcode 26.6:

    agent-workflow xcode test -project Reef.xcodeproj -scheme Reef \
      -destination 'platform=iOS Simulator,id=74211886-9A61-4AAD-B3F7-36141E4C0B47' \
      -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300 CODE_SIGNING_ALLOWED=NO

Results (all unsigned, `CODE_SIGNING_ALLOWED=NO`, which also checks the CI invocation):

- Final full scheme on the final source:
  `~/.local/share/reef-native-ios/evidence/20261022-release-software/full-final-Test-Reef-2026.10.22_15-38-54--0500.xcresult`.
  **Passed: 231 total, 229 passed, 0 failed, 2 skipped** (the 2 opt-in probes). That is 222 Swift Testing tests in
  21 suites plus 9 UI tests, including the drag-reorder test.
- Unit tests on the same source: `~/.local/share/reef-native-ios/evidence/20261022-release-software/unit-final-Test-Reef-2026.10.22_15-35-36--0500.xcresult`. **Passed: 222 total, 220 passed, 0 failed, 2 skipped.**
- Guard sabotage, restored byte-identical each time:
  - background hold (3 guards): 7 tests / 17 issues failed;
  - queue `onMove` made a no-op: the drag UI test failed at the order assertion;
  - Pause / interruption checkpoint removed: 4 tests / 19 issues failed.

The unsigned Release device build passes with no compiler warnings. `scripts/check-scripts.sh --app <Release app>`
passes 70 of 70 checks.

## Render and interaction evidence (root-owned QA, fixture app, not audio or device proof)

- `~/.local/share/reef-native-ios/evidence/20261022-api-screens/`: Home, Library, detail pages,
  menus, Now Playing at default size in light mode and at the largest accessibility size in dark mode, source
  switch, Keep, max-text Search.
- `~/.local/share/reef-native-ios/evidence/20261022-batch3/root/`: queue, modes, swipe delete,
  synced-lyrics seek, cold restore while paused, max-type `QueueRow` (`queue-max-dark-r2.png`,
  `queue-max-dark-r2-scroll.png`), max lyrics.
- `~/.local/share/reef-native-ios/evidence/20261022-foundation/`: foundation, ATS, codec decode probes,
  signing failure log.

## CI (`.github/workflows/ios.yml`)

Runs on a `macos-26` runner with exactly `/Applications/Xcode_26.6.app`. If that Xcode is missing, the job fails
with an error; it never falls back to another version. Steps:

1. Validate the release inputs.
2. Resolve or create the simulator (`scripts/ci-simulator.sh --runtime "iOS 26.5" --device-type "iPhone 17e"`) and
   use its explicit UDID.
3. Run the fixture tests with `CODE_SIGNING_ALLOWED=NO` and per-test time limits.
4. Build the unsigned Release device build.
5. Validate the built app and run the script self-test.

The xcresult and logs are uploaded only when a step fails. Permissions are `contents: read`. There are no signing,
account or provisioning flags, and nothing is published. The existing `ci.yml` (backend and JS) is unchanged.
**This workflow has not been pushed or run on GitHub.** If GitHub's `macos-26` image does not provide Xcode 26.6
with the iOS 26.5 runtime, the job fails visibly. Do not change the runner or toolchain without changing this
requirement on purpose. To run the same steps without the local wrapper, use plain `xcodebuild` with
`-derivedDataPath`, as the workflow does.

## Delivered artifacts

Folder: `~/.local/share/reef-native-ios/releases/13c02edaaaf310a4de699edc2ab9fd1b5150953d/`.

- `Reef-1.0.0-1-unsigned-13c02edaaaf3.xcarchive.zip`: optimized Release arm64 iPhoneOS archive, unsigned, no profile.
- `Reef-source-13c02edaaaf3.tar.gz`: exact committed native source and CI workflow.
- `test-summary.json`: root-exported final result, **229 passed, 0 failed, 2 skipped, 231 total**.
- `ROOT-ACCEPTANCE.md`, `WORKER-REPORT.md`, `verification.json`, `archive.log`, `manifest.json`, `DELIVERY.md` and `SHA256SUMS`.

Root verified zip integrity and the packaged executable against the manifest, signature/profile absence, source
provenance and all delivery-file checksums. Archive SHA-256:
`e6e0c0486338753178c889d47687e1c42cacee830d690ad4b30735cc41c678e8`.
This is **not an installable IPA**. No new signing/device probe or hosted CI run occurred. The archive was built once
from clean source `13c02edaaaf310a4de699edc2ab9fd1b5150953d`; later documentation-only commits do not change it.

## Reproducing an unsigned archive from a new accepted commit

    ios/scripts/archive-unsigned.sh --runner wrapper \
      --evidence <final full-suite .xcresult> --evidence /tmp/reef-ios-release-software-report.md

The script refuses uncommitted `ios/` changes, a version of Xcode other than 26.6, and an existing
`~/.local/share/reef-native-ios/releases/<commit>/` folder. It runs
`clean archive -configuration Release -destination generic/platform=iOS CODE_SIGNING_ALLOWED=NO`, then checks the
archived app and the log: optimized, no DEBUG, no fixtures or test bundles, unsigned. It also checks that HEAD and
`ios/` did not change during the build. It writes the `Reef-1.0.0-1-unsigned-<commit>.xcarchive.zip` file,
`archive.log`, `manifest.json` (source commit, toolchain, checksums, evidence, open gates) and `SHA256SUMS`
(verified with `shasum -a 256 -c`). `--dry-run` prints the plan without building. **The output is not an installable
IPA.** Unsigned, it has no provisioning profile and so no profile expiration.

## Signed delivery and signing correction

**Owner amendment, 2026-10-22**: owner's team `73ZXCGB2HV` and required development provisioning approved.
Existing certificate SHA1 `4D2B26B4F98FB2A974080181572E3199DD595587` already belongs to that team: certificate
subject OU=73ZXCGB2HV, O=<owner>. CN suffix JUGT636994 is not the team ID. Earlier no-account diagnosis
came from the incorrect project team pin; existing Xcode account was correct. Same certificate/private key reused.
Post-export `security find-identity` still shows the same two existing identities; no new local signing identity.

Signed output:
`~/.local/share/reef-native-ios/releases/43f21d26d4ed041896a4a05381ea51aab082d331-device/`

- `export/Reef.ipa`, `Reef-1.0.0-1-development-43f21d26d4ed.xcarchive.zip`, exact source tarball.
- `verification.json`, `signing.txt`, `ipa-signing.txt`, archive/export/install logs and `SHA256SUMS`.
- `DELIVERY.md`: exact successful archive/export/update commands with existing account, automatic signing,
  method `debugging`, local destination `export`, team73ZXCGB2HV, pinned certificate and required verification.

Root independently verified archive and exported IPA signatures/team/leaf certificate, profile development
entitlement/device membership and dates. Actual app/build-log/project validation passes: optimized Release,
Swift6 strict/warnings-errors, no DEBUG/fixtures/test bundles. All14 delivery checksums verified. Existing final
229 passed/0 failed/2 skipped software result reused: app/test/CI source unchanged. Signing script checks72/72;
version-check SIGPIPE fix passed wrong-Xcode refusal10/10 and actual validation. Hosted CI never run.

Automatic archive reused existing Xcode-managed wildcard profile (UUID redacted)
(team73ZXCGB2HV, existing certificate and phone). Automatic local IPA export refreshed that wildcard profile to
a newer one (UUID redacted), including the same pinned signing certificate and phone. No publication.

Manual helper limitation: `scripts/export-development.sh` is for a custom manually managed profile. The existing
Xcode-managed wildcard profile passes cryptographic/device checks but Xcode rejects manual archive mode:
`Provisioning profile "iOS Team Provisioning Profile: *" is Xcode managed, but signing settings require a manually managed profile.`
That failed log remains in sibling `<source>-signed/archive.log`; automatic mode then succeeded. Use actual
successful automatic procedure in delivered `DELIVERY.md` for the current managed profile. No manual managed-profile success claimed.

## Physical gates (signed install/launch/audio smoke passed; endurance pending)

Root installed archive app and launched `com.dreamingofu.reef` 1.0.0 (1) at 20:01 CDT via
`agent-workflow install-ios --device <COREDEVICE_ID> --app <delivery>/Reef.xcarchive/Products/Applications/Reef.app --launch`.
Read-only device app query independently confirms installed version/build. Data preserved; never uninstalled.
Phone hardware UDID (redacted), iPhone SE/iOS27.0; USB pairing/tunnel/DDI/Developer Mode work.

1. **Passed:** signed install and launch (root command evidence); real playback (owner: "Yes, audio plays").
2. **Smoke passed, full count pending:** navigation between Home/Search/Library preserves audio (owner: "Both work").
   At least50 transitions still required.
3. **In progress, not passed:**30 minutes locked/background across automatic transitions. Owner said they will
   reply after30 minutes. Installed build stays untouched during test. No claim of background monitoring after root turn ends.
4. **Smoke passed, full controls/routes pending:** lock-screen Pause/Play resumes audio (owner: "Both work").
   Next/previous/seek and audio-route changes still open.
5. **Pending:** Wi-Fi/cellular change, Tailscale loss/reconnect, Android server restart. No backend/network disruption performed.
6. **Pending:** each enabled source and kept file format. Actual first track audible; no claim of all-format coverage.
7. **Pending:** likes and playlists consistent between native and web.

**Ready=false** until required remaining physical gates pass. Owner confirmations are physical evidence,
separate from simulator/fixture source/UI proof.

## Updating and renewing

Use signed delivery `DELIVERY.md` automatic-signing commands in the existing approved owner account/team.
Commit accepted source first, build to a fresh directory, verify archive/IPA signature, exact team/certificate and
hardware UDID, then install/launch through `agent-workflow install-ios`. This is an in-place update; never uninstall.
No push, main merge, App Store/TestFlight upload, backend deploy, new account, billing or permission changes.

Installed archive profile expires **2027-07-14 01:39:32 UTC**. Exported IPA profile expires
**2027-10-23 01:02:07 UTC**. Both use the pinned certificate expiring earlier:
**2027-06-30 06:09:27 UTC**. Renew/rebuild before the earlier certificate deadline. Legacy other certificates listed
inside the profile do not change this app's selected leaf-certificate date. Keep same account/team/bundle identity;
verify renewed assets before replacing app, preserving its data. Web app remains available as fallback.
