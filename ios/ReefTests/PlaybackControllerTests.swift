import Foundation
import Testing
@testable import Reef

@MainActor
struct PlaybackControllerTests {
    // MARK: Basic transitions

    @Test func playingAQueueLoadsTheStreamAndStartsOnceReady() {
        let h = PlaybackHarness()
        h.controller.play(PlaybackHarness.tracks, startingAt: 1)

        #expect(h.engine.lastURL?.absoluteString == "http://reef.test:5274/api/stream/nd%3Atwo")
        #expect(h.controller.status == .loading)
        #expect(h.engine.playCount == 0)

        h.engine.emit(.ready(duration: 201.5))
        #expect(h.engine.playCount == 1)
        #expect(h.session.activations == 1)
        #expect(h.controller.duration == 201.5)

        h.engine.emit(.playing)
        #expect(h.controller.status == .playing)
        #expect(h.nowPlaying.latest?.title == "Two")
        #expect(h.nowPlaying.latest?.rate == 1)
        #expect(h.nowPlaying.latest?.hasNext == true)
    }

    @Test func nonFiniteDurationsFallBackToTheTrackDuration() {
        let h = PlaybackHarness()
        h.controller.play(PlaybackHarness.tracks, startingAt: 0)
        h.engine.emit(.ready(duration: .infinity))
        #expect(h.controller.duration == 100)
        h.engine.emit(.ready(duration: .nan))
        #expect(h.controller.duration == 100)

        h.controller.play(PlaybackHarness.tracks, startingAt: 2)
        h.engine.emit(.ready(duration: nil))
        #expect(h.controller.duration == nil)
        #expect(h.nowPlaying.latest?.duration == nil)
    }

    @Test func endedAdvancesAndTheQueueEndStopsWithoutWrapping() {
        let h = PlaybackHarness()
        h.startPlaying(at: 1)
        h.engine.emit(.ended)
        #expect(h.controller.currentIndex == 2)
        #expect(h.controller.wantsToPlay)
        h.engine.emit(.ready(duration: 30))
        h.engine.emit(.playing)

        h.engine.emit(.ended)
        #expect(h.controller.currentIndex == 2)
        #expect(h.controller.status == .paused)
        #expect(!h.controller.wantsToPlay)
        #expect(h.engine.loads.count == 2)
        #expect(h.engine.seeks.last == 0)

        // Play after the end starts the last track again.
        let plays = h.engine.playCount
        h.controller.play()
        #expect(h.engine.playCount == plays + 1)
    }

    @Test func seekBeforeReadyIsAppliedOnceReadyAndClampedToTheDuration() {
        let h = PlaybackHarness()
        h.controller.play(PlaybackHarness.tracks, startingAt: 0)
        h.controller.seek(to: 42)
        #expect(h.engine.seeks.isEmpty)
        h.engine.emit(.ready(duration: 100))
        #expect(h.engine.seeks == [42])

        h.controller.seek(to: 500)
        #expect(h.engine.seeks.last == 100)
        h.controller.seek(to: -3)
        #expect(h.engine.seeks.last == 0)
    }

    @Test func previousRestartsAfterAFewSecondsOtherwiseGoesBack() {
        let h = PlaybackHarness()
        h.startPlaying(at: 1)
        h.engine.emit(.progress(10))
        h.controller.previous()
        #expect(h.controller.currentIndex == 1)
        #expect(h.engine.seeks.last == 0)

        h.engine.emit(.progress(1))
        h.controller.previous()
        #expect(h.controller.currentIndex == 0)
    }

    @Test func remoteCommandsMapToTheController() {
        let h = PlaybackHarness()
        h.startPlaying(at: 0)
        h.controller.perform(.pause)
        #expect(!h.controller.wantsToPlay)
        h.controller.perform(.togglePlayPause)
        #expect(h.controller.wantsToPlay)
        h.controller.perform(.seek(to: 12))
        #expect(h.engine.seeks.last == 12)
        h.controller.perform(.next)
        #expect(h.controller.currentIndex == 1)
        h.controller.perform(.previous)
        #expect(h.controller.currentIndex == 0)
    }

    // MARK: Intent

    @Test func pauseBeforeReadyIsKeptWhenTheItemBecomesReady() {
        let h = PlaybackHarness()
        h.controller.play(PlaybackHarness.tracks, startingAt: 0)
        h.controller.pause()
        h.engine.emit(.ready(duration: 100))
        #expect(h.engine.playCount == 0)
        #expect(h.controller.status == .paused)
    }

    @Test func audioStartingOnItsOwnAfterPauseIsPausedAgain() {
        let h = PlaybackHarness()
        h.startPlaying()
        h.controller.pause()
        let pauses = h.engine.pauseCount
        h.engine.emit(.playing)
        #expect(h.engine.pauseCount == pauses + 1)
        #expect(h.controller.status == .paused)
        #expect(h.nowPlaying.latest?.rate == 0)
    }

    // MARK: Stale callbacks

    @Test func callbacksFromAReplacedItemAreIgnored() {
        let h = PlaybackHarness()
        h.startPlaying(at: 0)
        let old = h.engine.lastID
        h.controller.next()

        h.engine.emit(.failed("late failure"), id: old)
        h.engine.emit(.ended, id: old)
        h.engine.emit(.ready(duration: 999), id: old)
        h.engine.emit(.progress(77), id: old)

        #expect(h.controller.currentIndex == 1)
        #expect(h.controller.status == .loading)
        #expect(h.controller.retryCount == 0)
        #expect(h.controller.duration == 200)
        #expect(h.controller.elapsed == 0)
        #expect(h.sleeper.requested.isEmpty)
    }

    // MARK: Retries

    @Test func failuresRetryAfterOneTwoAndFourSecondsThenStopWithoutSkipping() async throws {
        let h = PlaybackHarness()
        h.startPlaying(at: 0)
        h.engine.emit(.progress(30))

        for (attempt, seconds) in [1, 2, 4].enumerated() {
            h.engine.emit(.failed("network"))
            #expect(h.controller.status == .retrying(attempt: attempt + 1))
            #expect(await waitUntil { h.sleeper.pendingCount == 1 })
            #expect(h.sleeper.requested.last == .seconds(seconds))
            h.sleeper.fireAll()
            #expect(await waitUntil { h.engine.loads.count == attempt + 2 })
            // Same track, a fresh upstream URL, resumed where it failed.
            let url = try #require(h.engine.lastURL)
            #expect(url.path() == "/api/stream/aaaaaaaaaa1")
            #expect(url.query()?.hasPrefix("fresh=") == true)
            h.engine.emit(.ready(duration: 100))
            #expect(h.engine.seeks.last == 30)
        }

        h.engine.emit(.failed("still broken"))
        #expect(h.controller.status == .failed("still broken"))
        #expect(!h.controller.wantsToPlay)
        #expect(h.controller.currentIndex == 0)
        #expect(h.sleeper.requested.count == 3)
        #expect(await waitUntil { h.sleeper.pendingCount == 0 })
        #expect(h.engine.loads.count == 4)
    }

    @Test func playAfterGivingUpReloadsWithAFreshRetryBudget() async {
        let h = PlaybackHarness()
        let policy = RetryPolicy(delays: [])
        let controller = PlaybackController(
            api: ReefAPI(server: PlaybackHarness.server, transport: FakeTransport()),
            engine: h.engine, audioSession: h.session, nowPlaying: h.nowPlaying, sleeper: h.sleeper,
            retryPolicy: policy
        )
        controller.play(PlaybackHarness.tracks, startingAt: 0)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.progress(12))
        h.engine.emit(.failed("gone"))
        #expect(controller.status == .failed("gone"))

        controller.play()
        #expect(h.engine.loads.count == 2)
        #expect(h.engine.lastURL?.query()?.hasPrefix("fresh=") == true)
        #expect(controller.retryCount == 0)
        h.engine.emit(.ready(duration: 100))
        #expect(h.engine.seeks.last == 12)
    }

    @Test func pauseCancelsAPendingRetry() async {
        let h = PlaybackHarness()
        h.startPlaying()
        h.engine.emit(.failed("network"))
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })

        h.controller.pause()
        #expect(await waitUntil { h.sleeper.cancelledCount == 1 })
        #expect(h.engine.loads.count == 1)
        #expect(h.controller.status == .paused)

        // Play reloads the failed track itself.
        h.controller.play()
        #expect(h.engine.loads.count == 2)
        #expect(h.controller.currentIndex == 0)
    }

    @Test func changingTrackCancelsAPendingRetry() async {
        let h = PlaybackHarness()
        h.startPlaying()
        h.engine.emit(.failed("network"))
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })

        h.controller.next()
        #expect(await waitUntil { h.sleeper.cancelledCount == 1 })
        #expect(h.controller.currentIndex == 1)
        #expect(h.controller.retryCount == 0)
        #expect(h.engine.loads.count == 2)
    }

    @Test func changingServerCancelsAPendingRetryAndStops() async {
        let h = PlaybackHarness()
        h.startPlaying()
        h.engine.emit(.failed("network"))
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })

        let other = ReefAPI(server: ServerAddress("http://other.test:1")!, transport: FakeTransport())
        h.controller.serverDidChange(to: other)
        #expect(await waitUntil { h.sleeper.cancelledCount == 1 })
        #expect(h.controller.status == .idle)
        #expect(h.controller.currentTrack == nil)
        #expect(h.engine.stopCount == 1)
        #expect(h.engine.loads.count == 1)
        #expect(h.nowPlaying.snapshots.last == .some(nil))

        h.controller.play(PlaybackHarness.tracks, startingAt: 0)
        #expect(h.engine.lastURL?.host() == "other.test")
    }

    @Test func aFailureWhilePausedDoesNotRetry() {
        let h = PlaybackHarness()
        h.startPlaying()
        h.controller.pause()
        h.engine.emit(.failed("expired"))
        #expect(h.sleeper.requested.isEmpty)
        #expect(h.controller.status == .failed("expired"))
    }

    // MARK: Interruptions and routes

    @Test func interruptionResumesOnlyWhenPlaybackWasIntended() {
        let h = PlaybackHarness()
        h.startPlaying()
        let plays = h.engine.playCount

        h.controller.interruptionBegan()
        #expect(h.controller.status == .paused)
        h.engine.emit(.playing) // a stray callback during the interruption
        #expect(h.controller.status == .paused)
        h.controller.interruptionEnded(shouldResume: true)
        #expect(h.engine.playCount == plays + 1)
        #expect(h.controller.wantsToPlay)
    }

    @Test func interruptionDoesNotResumeAfterAnIntentionalPause() {
        let h = PlaybackHarness()
        h.startPlaying()
        h.controller.pause()
        let plays = h.engine.playCount
        h.controller.interruptionBegan()
        h.controller.interruptionEnded(shouldResume: true)
        #expect(h.engine.playCount == plays)
        #expect(!h.controller.wantsToPlay)
    }

    @Test func pausingDuringAnInterruptionWins() {
        let h = PlaybackHarness()
        h.startPlaying()
        let plays = h.engine.playCount
        h.controller.interruptionBegan()
        h.controller.pause()
        h.controller.interruptionEnded(shouldResume: true)
        #expect(h.engine.playCount == plays)
        #expect(h.controller.status == .paused)
    }

    @Test func interruptionEndingWithoutShouldResumeStaysPaused() {
        let h = PlaybackHarness()
        h.startPlaying()
        let plays = h.engine.playCount
        h.controller.interruptionBegan()
        h.controller.interruptionEnded(shouldResume: false)
        #expect(h.engine.playCount == plays)
        #expect(!h.controller.wantsToPlay)
        #expect(h.controller.status == .paused)
    }

    @Test func readyDuringAnInterruptionDoesNotStartAudio() {
        let h = PlaybackHarness()
        h.controller.play(PlaybackHarness.tracks, startingAt: 0)
        h.controller.interruptionBegan()
        h.engine.emit(.ready(duration: 100))
        #expect(h.engine.playCount == 0)
        h.controller.interruptionEnded(shouldResume: true)
        #expect(h.engine.playCount == 1)
    }

    @Test func losingTheOutputDevicePauses() {
        let h = PlaybackHarness()
        h.startPlaying()
        h.controller.outputDeviceBecameUnavailable()
        #expect(!h.controller.wantsToPlay)
        #expect(h.controller.status == .paused)
        #expect(h.engine.pauseCount >= 1)
    }
}
