import Foundation
import Testing
@testable import Reef

/// Regressions for the root review of the first controller draft (interruption, duplicate failure, stale
/// progress) plus queue rules for import placeholders.
@MainActor
struct PlaybackRegressionTests {
    @Test func interruptionPausesTheEngineExplicitly() {
        let h = PlaybackHarness()
        h.startPlaying()
        let pauses = h.engine.pauseCount
        h.controller.interruptionBegan()
        #expect(h.engine.pauseCount == pauses + 1)
        #expect(h.nowPlaying.latest?.rate == 0)
    }

    @Test func playWhileTheSystemStillHoldsTheSessionWaitsForTheInterruptionToEnd() {
        let h = PlaybackHarness()
        h.startPlaying()
        h.controller.interruptionBegan()
        h.controller.pause()
        let plays = h.engine.playCount

        h.session.refusesActivation = true
        h.controller.play()
        #expect(h.engine.playCount == plays)
        #expect(h.controller.status == .paused)
        h.engine.emit(.playing) // still interrupted: honoured as a pause
        #expect(h.engine.playCount == plays)

        // The listener asked for audio during the interruption, so it resumes even without shouldResume.
        h.session.refusesActivation = false
        h.controller.interruptionEnded(shouldResume: false)
        #expect(h.engine.playCount == plays + 1)
        #expect(h.controller.wantsToPlay)
    }

    @Test func playAfterTheSystemGaveTheSessionBackEndsTheInterruption() {
        // iOS doesn't promise an `ended` notification; a successful activation is the system handing audio back.
        let h = PlaybackHarness()
        h.startPlaying()
        h.controller.interruptionBegan()
        h.controller.pause()
        let plays = h.engine.playCount
        h.controller.play()
        #expect(h.engine.playCount == plays + 1)
        // A late `ended` after that changes nothing.
        h.controller.interruptionEnded(shouldResume: true)
        #expect(h.engine.playCount == plays + 1)
    }

    @Test func changingTrackDuringAnInterruptionKeepsAudioOff() {
        let h = PlaybackHarness()
        h.startPlaying()
        h.controller.interruptionBegan()
        h.controller.next()
        h.engine.emit(.ready(duration: 200))
        let plays = h.engine.playCount
        #expect(h.controller.status == .paused)
        h.controller.interruptionEnded(shouldResume: true)
        #expect(h.engine.playCount == plays + 1)
        #expect(h.controller.currentIndex == 1)
    }

    @Test func aFailureReportedTwiceForOneLoadIsHandledOnce() async {
        let h = PlaybackHarness()
        h.startPlaying()
        h.engine.emit(.failed("item status failed"))
        h.engine.emit(.failed("failed to play to end"))
        #expect(h.controller.retryCount == 1)
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })
        #expect(h.sleeper.requested == [.seconds(1)])

        h.sleeper.fireAll()
        #expect(await waitUntil { h.engine.loads.count == 2 })
        // Only one reload, and the new load's own failure counts as the second attempt.
        h.engine.emit(.failed("again"))
        #expect(h.controller.retryCount == 2)
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })
        #expect(h.engine.loads.count == 2)
    }

    @Test func eventsAfterAFailureOfTheSameLoadAreIgnored() {
        let h = PlaybackHarness()
        h.startPlaying()
        h.engine.emit(.failed("broken"))
        let plays = h.engine.playCount
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)
        h.engine.emit(.ended)
        #expect(h.engine.playCount == plays)
        #expect(h.controller.currentIndex == 0)
        #expect(h.controller.status == .retrying(attempt: 1))
    }

    @Test func progressBeforeReadyDoesNotMoveTheResumePoint() {
        let h = PlaybackHarness()
        h.controller.play(PlaybackHarness.tracks, startingAt: 0)
        h.controller.seek(to: 40)
        h.engine.emit(.progress(0))
        #expect(h.controller.elapsed == 40)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.progress(40.5))
        #expect(h.controller.elapsed == 40.5)
    }

    /// Intended change (player batch): placeholders are queued in order now and matched before they play; their
    /// `pq:` id is still never streamed.
    @Test func placeholdersAreQueuedInOrderButNeverStreamed() async {
        let h = PlaybackHarness()
        let tracks = [
            Track(id: "pq:0123abcd", title: "Unmatched", artist: "X"),
            Track(id: "aaaaaaaaaa1", title: "One", artist: "A"),
            Track(id: "pq:fedcba98", title: "Unmatched 2", artist: "Y"),
            Track(id: "nd:two", title: "Two", artist: "B"),
        ]
        h.controller.play(tracks, startingAt: 0)
        #expect(h.controller.queueIDs == ["pq:0123abcd", "aaaaaaaaaa1", "pq:fedcba98", "nd:two"])
        #expect(h.engine.loads.isEmpty)
        #expect(h.controller.currentTrack?.id == "pq:0123abcd")
        // The fake transport has no /api/match: the lookup fails, nothing streams and nothing is skipped.
        #expect(await waitUntil {
            if case .failed = h.controller.status { return true }
            return false
        })
        #expect(h.engine.loads.isEmpty)
        #expect(h.controller.currentIndex == 0)

        h.controller.play(tracks, startingAt: 3)
        #expect(h.controller.currentTrack?.id == "nd:two")
        #expect(h.engine.lastURL?.path(percentEncoded: true) == "/api/stream/nd%3Atwo")
    }
}
