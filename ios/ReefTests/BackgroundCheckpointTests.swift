import Foundation
import Testing
@testable import Reef

/// The listen checkpoint (going to the background, Pause, an interruption, a lost output device) asks the system
/// for background time before its report starts and gives it back exactly once: when every report on its way or waiting is answered (stored or failed), when the time runs
/// out, or when the app is back in the foreground. Overlapping checkpoints share one stretch.
@MainActor
struct BackgroundCheckpointTests {
    private func harness(gated: Bool = true) -> (PlaybackHarness, RecordingListenSender, RecordingBackgroundTasks) {
        let sender = RecordingListenSender()
        sender.gated = gated
        let background = RecordingBackgroundTasks()
        return (PlaybackHarness(listens: sender, background: background), sender, background)
    }

    private func playing(_ h: PlaybackHarness, heard seconds: Double = 20) {
        h.startPlaying()
        h.listen(from: 0, for: seconds)
    }

    /// Lets any leftover report tasks run, then checks nothing more was ended.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func theCheckpointHoldsBackgroundTimeUntilItsReportIsStored() async {
        let (h, sender, background) = harness()
        playing(h)
        h.controller.appDidEnterBackground()
        #expect(background.begun.count == 1)
        #expect(await waitUntil { sender.waitingCount == 1 })
        // The report is on its way inside the held time.
        #expect(background.open.count == 1)
        #expect(sender.reports.first?.report.played == 20)
        #expect(sender.reports.first?.report.skipped == false)

        sender.release()
        #expect(await waitUntil { background.ended.count == 1 })
        await settle()
        #expect(background.ended == background.begun)
        #expect(sender.reports.count == 1)
    }

    @Test func aFailedCheckpointGivesTheTimeBackOnceAndIsNotResent() async {
        let (h, sender, background) = harness()
        playing(h)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.waitingCount == 1 })
        sender.release(stored: false)
        #expect(await waitUntil { background.ended.count == 1 })
        await settle()
        #expect(background.ended == background.begun)
        #expect(sender.reports.count == 1)
    }

    @Test func nothingToReportGivesTheTimeBackAtOnce() async {
        let (h, sender, background) = harness()
        // No play at all, then a play under a second: nothing to send either time.
        h.controller.appDidEnterBackground()
        playing(h, heard: 0.5)
        h.controller.appDidEnterBackground()
        #expect(background.begun.count == 2)
        #expect(background.ended == background.begun)
        await settle()
        #expect(sender.reports.isEmpty)
    }

    @Test func aCheckpointWithNothingNewStillWaitsForTheReportAlreadyOnItsWay() async {
        let (h, sender, background) = harness()
        playing(h)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.waitingCount == 1 })
        h.controller.appDidBecomeActive()
        #expect(background.ended.count == 1)
        // Back to the background with the same time heard: no new report, but the one on its way is still held.
        h.controller.appDidEnterBackground()
        #expect(background.begun.count == 2)
        #expect(background.open == Array(background.begun.dropFirst()))
        await settle()
        #expect(sender.reports.count == 1)

        sender.release()
        #expect(await waitUntil { background.ended.count == 2 })
        await settle()
        #expect(background.ended == background.begun)
    }

    @Test func overlappingCheckpointsShareOneHoldUntilTheFinalReportLandsLast() async {
        let (h, sender, background) = harness()
        playing(h)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.waitingCount == 1 })
        h.listen(from: 20, for: 5)
        h.controller.appDidEnterBackground()      // coalesced: waits for the first
        h.listen(from: 25, for: 5)
        h.controller.next()                       // the final skip replaces the waiting checkpoint
        #expect(background.begun.count == 1)

        sender.release()
        #expect(await waitUntil { sender.waitingCount == 1 && sender.reports.count == 2 })
        // The first is answered, the final one is on its way: still held.
        #expect(background.open.count == 1)
        sender.release()
        #expect(await waitUntil { background.ended.count == 1 })
        await settle()
        #expect(background.ended == background.begun)
        #expect(sender.reports.map(\.report.played) == [20, 30])
        #expect(sender.reports.map(\.report.skipped) == [false, true])
    }

    @Test func runningOutOfTimeEndsTheHoldOnceAndALaterAnswerDoesNotEndItAgain() async throws {
        let (h, sender, background) = harness()
        playing(h)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.waitingCount == 1 })
        let first = try #require(background.begun.first)
        background.expire(first)
        #expect(background.ended == [first])
        background.expire(first)                  // a repeated expiry changes nothing
        #expect(background.ended == [first])

        sender.release()
        await settle()
        #expect(background.ended == [first])
        #expect(sender.reports.count == 1)

        // The next checkpoint asks for new time, and gives it back once.
        h.listen(from: 20, for: 5)
        h.controller.appDidEnterBackground()
        #expect(background.begun.count == 2)
        #expect(await waitUntil { sender.waitingCount == 1 })
        background.expire(first)                  // the old stretch's late expiry leaves the new one alone
        #expect(background.open == Array(background.begun.dropFirst()))
        sender.release()
        #expect(await waitUntil { background.ended.count == 2 })
        await settle()
        #expect(background.ended == background.begun)
        #expect(sender.reports.map(\.report.played) == [20, 25])
    }

    @Test func timeThatExpiresWhileItIsGrantedIsGivenBackAtOnce() async {
        let (h, sender, background) = harness()
        background.expiresWhileBeginning = true
        playing(h)
        h.controller.appDidEnterBackground()
        #expect(background.ended == background.begun)
        #expect(background.ended.count == 1)
        // The report still goes; its answer ends nothing more.
        #expect(await waitUntil { sender.waitingCount == 1 })
        sender.release()
        await settle()
        #expect(background.ended.count == 1)
    }

    @Test func returningToTheForegroundGivesTheTimeBackOnce() async {
        let (h, sender, background) = harness()
        playing(h)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.waitingCount == 1 })
        h.controller.appDidBecomeActive()
        h.controller.appDidBecomeActive()
        #expect(background.ended == background.begun)
        sender.release()
        await settle()
        #expect(background.ended.count == 1)
    }

    @Test func withoutBackgroundTimeTheCheckpointStillGoes() async {
        let (h, sender, background) = harness()
        background.grants = false
        playing(h)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.waitingCount == 1 })
        sender.release()
        await settle()
        #expect(sender.reports.count == 1)
        #expect(background.ended.isEmpty)
    }

    @Test func pauseAfterLongBackgroundListeningReportsThePlaySoFarUnderBackgroundTime() async {
        let (h, sender, background) = harness()
        h.startPlaying()
        h.controller.appDidEnterBackground()      // nothing heard yet: nothing to send
        #expect(background.ended == background.begun)
        h.listen(from: 0, for: 900)               // 15 minutes in the background
        h.controller.pause()                      // from the lock screen; the app may be suspended next
        #expect(background.begun.count == 2)
        #expect(await waitUntil { sender.waitingCount == 1 })
        #expect(background.open.count == 1)
        sender.release()
        #expect(await waitUntil { background.ended.count == 2 })

        // The same play goes on after Play: the final report updates the same entry with the whole time.
        h.controller.play()
        h.engine.emit(.playing)
        h.listen(from: 900, for: 10)
        h.controller.next()
        #expect(await waitUntil { sender.waitingCount == 1 })
        sender.release()
        await settle()
        #expect(sender.reports.map(\.report.played) == [900, 910])
        #expect(sender.reports.map(\.report.skipped) == [false, true])
        #expect(Set(sender.reports.map(\.report.startedAt)).count == 1)
        #expect(background.ended == background.begun)
    }

    @Test func interruptionsAndALostOutputDeviceCheckpointTheSamePlay() async {
        let (h, sender, background) = harness()
        playing(h)
        h.controller.interruptionBegan()          // a call: the system holds the session
        #expect(await waitUntil { sender.waitingCount == 1 })
        #expect(background.open.count == 1)
        sender.release()
        #expect(await waitUntil { background.ended.count == 1 })

        h.controller.interruptionEnded(shouldResume: true)
        h.engine.emit(.playing)
        h.listen(from: 20, for: 5)
        h.controller.outputDeviceBecameUnavailable()   // headphones unplugged
        #expect(await waitUntil { sender.waitingCount == 1 })
        #expect(background.open.count == 1)
        sender.release()
        #expect(await waitUntil { background.ended.count == 2 })
        await settle()
        #expect(sender.reports.map(\.report.played) == [20, 25])
        #expect(sender.reports.map(\.report.skipped) == [false, false])
        #expect(Set(sender.reports.map(\.report.startedAt)).count == 1)
        #expect(background.ended == background.begun)
    }

    @Test func repeatedPauseAndBackgroundCheckpointsCoalesceAndTheFinalTotalLandsLast() async {
        let (h, sender, background) = harness()
        playing(h)
        h.controller.pause()                      // 20 s on its way
        #expect(await waitUntil { sender.waitingCount == 1 })
        h.controller.appDidEnterBackground()      // nothing new: shares the hold, no second report
        h.controller.pause()
        #expect(background.begun.count == 1)
        h.controller.play()
        h.engine.emit(.playing)
        h.listen(from: 20, for: 5)
        h.controller.pause()                      // 25 s waits for the first
        h.controller.next()                       // the final skip replaces the waiting checkpoint
        #expect(background.begun.count == 1)
        await settle()
        #expect(sender.reports.count == 1)

        sender.release()
        #expect(await waitUntil { sender.waitingCount == 1 && sender.reports.count == 2 })
        #expect(background.open.count == 1)
        sender.release()
        #expect(await waitUntil { background.ended.count == 1 })
        await settle()
        #expect(sender.reports.map(\.report.played) == [20, 25])
        #expect(sender.reports.map(\.report.skipped) == [false, true])
        #expect(background.ended == background.begun)
    }

    @Test func theHoldCoversWaitingPlaysOfEveryServerUntilTheLastIsAnswered() async {
        let sender = RecordingListenSender()
        sender.gated = true
        let background = RecordingBackgroundTasks()
        let reporter = ListenReporter(sender: sender, background: background)
        let servers = [PlaybackHarness.server, ServerAddress("http://old.test:5274")!]
        let clock = ManualClock()
        for index in 0...ListenReporter.maxInFlight {
            let api = ReefAPI(server: servers[index % 2], transport: FakeTransport())
            let record = ListenRecord(track: Track(id: "mc:\(index)", title: "\(index)", artist: "X"), api: api,
                                      startedAt: clock.now + Double(index))
            record.advance(to: 0, at: 0)
            record.advance(to: 5, at: 5)
            reporter.report(record, skipped: true, at: clock.now + 100)
        }
        #expect(await waitUntil { sender.waitingCount == ListenReporter.maxInFlight })
        #expect(reporter.waitingCount == 1)

        // Backgrounded with no play of its own: the reports already queued are held.
        reporter.checkpoint(nil, at: clock.now + 101)
        #expect(reporter.holdsBackgroundTime)
        for answered in 1...ListenReporter.maxInFlight {
            sender.release()
            #expect(await waitUntil { sender.reports.count == ListenReporter.maxInFlight + 1 })
            #expect(await waitUntil { sender.waitingCount == ListenReporter.maxInFlight + 1 - answered })
            #expect(background.open.count == 1)
        }
        sender.release()
        #expect(await waitUntil { background.ended.count == 1 })
        #expect(!reporter.holdsBackgroundTime)
        #expect(background.begun.count == 1)
        // Each play went to its own server, in order.
        #expect(sender.reports.map(\.report.track.id) == (0...ListenReporter.maxInFlight).map { "mc:\($0)" })
        #expect(sender.reports.map(\.server) == (0...ListenReporter.maxInFlight).map { servers[$0 % 2] })
    }
}
