import Foundation
import Testing
@testable import Reef

/// Listen accounting: only seconds actually heard count; reports go once per change, in order, to the server the
/// play happened on; personalisation only when the server's settings ask for it.
@MainActor
struct ListenTests {
    private static let yt = Track(id: "aaaaaaaaaa1", title: "One", artist: "A", album: "Al", duration: 100,
                                  albumID: "MPREabcdefgh", artists: [ArtistCredit(name: "A", id: "UCabcdefghijklmnopqrstuv")],
                                  libraryID: "lib7")

    private func harness(gated: Bool = false) -> (PlaybackHarness, RecordingListenSender) {
        let sender = RecordingListenSender()
        sender.gated = gated
        return (PlaybackHarness(listens: sender), sender)
    }

    private func playing(_ h: PlaybackHarness, _ tracks: [Track] = PlaybackHarness.tracks, at index: Int = 0) {
        h.controller.play(tracks, startingAt: index)
        h.engine.emit(.ready(duration: tracks[index].duration))
        h.engine.emit(.playing)
    }

    @Test func aPlayIsReportedWithTheSecondsHeardWhenItIsLeft() async throws {
        let (h, sender) = harness()
        let started = h.clock.now
        playing(h, [Self.yt, PlaybackHarness.tracks[1]])
        h.listen(from: 0, for: 40)
        h.controller.next()
        #expect(await waitUntil { sender.reports.count == 1 })
        let sent = try #require(sender.reports.first)
        #expect(sent.server == PlaybackHarness.server)
        #expect(sent.report.played == 40)
        #expect(sent.report.skipped)
        #expect(sent.report.startedAt == Int(started.timeIntervalSince1970))
        #expect(sent.report.endedAt == Int(started.timeIntervalSince1970) + 40)
        #expect(!sent.report.viaLibrary)

        // The body is what `listens.make_entry` reads: canonical metadata, never the library copy's id.
        let body = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(sent.report)) as? [String: Any])
        #expect(body["id"] as? String == "aaaaaaaaaa1")
        #expect(body["channel"] as? String == "A")
        #expect(body["album"] as? String == "Al")
        #expect(body["album_id"] as? String == "MPREabcdefgh")
        #expect(body["played_s"] as? Double == 40)
        #expect(body["skipped"] as? Bool == true)
        #expect(body["via"] == nil)
        #expect(body["nd_id"] == nil)
    }

    @Test func seeksBackwardJumpsStallsPausesAndInterruptionsCountNothing() async throws {
        let (h, sender) = harness()
        playing(h)
        h.listen(from: 0, for: 10)                 // 10 s heard
        h.controller.seek(to: 60)                  // a jump forward: nothing until the seek completes
        h.engine.emit(.progress(10.5))             // already on its way from before the jump
        h.clock.advance(0.1)
        h.engine.emit(.progress(60))
        h.engine.emit(.seekCompleted)
        h.clock.advance(0.5)
        h.engine.emit(.progress(80))               // a progress jump bigger than the clock allows: nothing
        h.listen(from: 80, for: 2)                 // 2 s heard
        h.engine.emit(.progress(30))               // backwards: nothing
        h.listen(from: 30, for: 1)                 // 1 s heard

        h.engine.emit(.waiting)                    // stall
        h.clock.advance(5)
        h.engine.emit(.progress(31))
        h.engine.emit(.playing)
        h.listen(from: 31, for: 1)                 // 1 s heard

        h.controller.pause()
        h.clock.advance(20)
        h.listen(from: 32, for: 5)                 // paused: nothing
        h.controller.play()
        h.engine.emit(.playing)
        h.controller.interruptionBegan()
        h.listen(from: 37, for: 5)                 // interrupted: nothing
        h.controller.interruptionEnded(shouldResume: true)
        h.engine.emit(.playing)
        h.listen(from: 42, for: 2)                 // 2 s heard

        h.controller.next()
        // Pause checkpointed the 14 s heard so far (the interruption had nothing new); the final report has all 16.
        #expect(await waitUntil { sender.reports.count == 2 })
        #expect(sender.reports.map(\.report.played) == [14, 16])
        #expect(sender.reports.map(\.report.skipped) == [false, true])
    }

    @Test func progressQueuedBeforeASeekNeverCountsTheJump() async throws {
        let (h, sender) = harness()
        playing(h)
        h.engine.emit(.progress(10))
        h.clock.advance(1)
        h.engine.emit(.progress(11))               // 1 s heard
        h.controller.seek(to: 12)
        h.engine.emit(.progress(11))               // stale: from before the seek
        h.clock.advance(0.1)
        h.engine.emit(.progress(12))               // would be a 1 s "play" inside the jitter tolerance
        h.engine.emit(.seekCompleted)
        h.clock.advance(0.5)
        h.engine.emit(.progress(12.5))             // first progress after the seek: a new baseline
        h.clock.advance(0.5)
        h.engine.emit(.progress(13))               // 0.5 s heard

        // Small seeks in a row hold listening until the last one completes.
        h.controller.seek(to: 14)
        h.controller.seek(to: 15)
        h.engine.emit(.seekCompleted)
        h.clock.advance(0.5)
        h.engine.emit(.progress(15))
        h.clock.advance(0.5)
        h.engine.emit(.progress(15.5))             // still held: one seek is out
        h.engine.emit(.seekCompleted)
        h.clock.advance(0.5)
        h.engine.emit(.progress(16))
        h.clock.advance(0.5)
        h.engine.emit(.progress(16.5))             // 0.5 s heard

        // A seek back behaves the same.
        h.controller.seek(to: 2)
        h.clock.advance(0.5)
        h.engine.emit(.progress(17))
        h.engine.emit(.seekCompleted)
        h.clock.advance(0.5)
        h.engine.emit(.progress(2))
        h.clock.advance(0.5)
        h.engine.emit(.progress(2.5))              // 0.5 s heard

        h.controller.next()
        #expect(await waitUntil { sender.reports.count == 1 })
        #expect(sender.reports.first?.report.played == 2.5)
    }

    @Test func aSeekCompletionFromAReplacedItemDoesNotReleaseTheNewOne() async {
        let (h, sender) = harness()
        playing(h)
        h.controller.seek(to: 50)
        let old = h.engine.lastID
        h.controller.next()
        h.engine.emit(.ready(duration: 200))
        h.engine.emit(.playing)
        h.controller.seek(to: 30)
        h.engine.emit(.seekCompleted, id: old)     // the old item's: dropped
        h.listen(from: 0, for: 3)                  // still held by the new item's seek
        h.engine.emit(.seekCompleted)
        h.listen(from: 30, for: 3)                 // 3 s heard
        h.controller.next()
        #expect(await waitUntil { sender.reports.count == 1 })
        #expect(sender.reports.first?.report.played == 3)
        #expect(sender.reports.first?.report.track.id == "nd:two")
    }

    @Test func aSeekThatNeverCompletesHoldsOnlyTheAccountingAndALateCompletionReleasesNothingEarly() async {
        let (h, sender) = harness()
        playing(h)
        h.listen(from: 0, for: 2)                  // 2 s heard
        h.controller.seek(to: 20)
        h.listen(from: 20, for: 12)                // no completion for over 10 s: still held
        #expect(h.controller.status == .playing)   // playback itself goes on
        h.controller.seek(to: 40)                  // a newer seek on the same item
        h.engine.emit(.seekCompleted)              // the late completion of the first one
        h.listen(from: 40, for: 3)                 // held: the newer seek is still out
        h.engine.emit(.seekCompleted)
        h.listen(from: 43, for: 3)                 // 3 s heard
        h.controller.next()
        #expect(await waitUntil { sender.reports.count == 1 })
        #expect(sender.reports.first?.report.played == 5)
    }

    @Test func aRetryContinuesTheSamePlayWithoutCountingTheGap() async throws {
        let (h, sender) = harness()
        playing(h)
        h.listen(from: 0, for: 6)
        h.engine.emit(.failed("network"))
        h.clock.advance(1)
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })
        h.sleeper.fireAll()
        #expect(await waitUntil { h.engine.loads.count == 2 })
        h.engine.emit(.ready(duration: 100))      // resumes at 6 s: a seek
        h.engine.emit(.playing)
        h.listen(from: 0, for: 2)                 // held until that seek completes
        h.engine.emit(.seekCompleted)
        h.listen(from: 6, for: 4)
        h.engine.emit(.ended)
        #expect(await waitUntil { sender.reports.count == 1 })
        let report = try #require(sender.reports.first?.report)
        #expect(report.played == 10)
        #expect(!report.skipped)
    }

    @Test func underASecondIsNotReported() async {
        let (h, sender) = harness()
        playing(h)
        h.listen(from: 0, for: 0.5)
        h.controller.next()
        for _ in 0..<10 { await Task.yield() }
        #expect(sender.reports.isEmpty)
    }

    @Test func theBackgroundCheckpointIsUpdatedByTheFinalReportOfTheSamePlay() async throws {
        let (h, sender) = harness()
        playing(h)
        h.listen(from: 0, for: 20)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.reports.count == 1 })
        // Nothing new: no second report.
        h.controller.appDidEnterBackground()
        for _ in 0..<10 { await Task.yield() }
        #expect(sender.reports.count == 1)

        h.listen(from: 20, for: 15)
        h.controller.next()
        #expect(await waitUntil { sender.reports.count == 2 })
        let (checkpoint, final) = (sender.reports[0].report, sender.reports[1].report)
        #expect(checkpoint.played == 20)
        #expect(!checkpoint.skipped)
        #expect(final.played == 35)
        #expect(final.skipped)
        #expect(final.startedAt == checkpoint.startedAt)
    }

    @Test func aFinalSkipWaitsForTheCheckpointOfTheSamePlayAndLandsLast() async throws {
        let (h, sender) = harness(gated: true)
        playing(h)
        h.listen(from: 0, for: 20)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.waitingCount == 1 })
        // Left with exactly the same time while the checkpoint is on its way: it waits for it.
        h.controller.next()
        for _ in 0..<10 { await Task.yield() }
        #expect(sender.reports.count == 1)
        sender.release()
        #expect(await waitUntil { sender.reports.count == 2 })
        #expect(sender.reports.map(\.report.skipped) == [false, true])
        #expect(sender.reports.map(\.report.played) == [20, 20])
        sender.release()
    }

    @Test func aFailedReportIsNotResentButANewerOneStillGoes() async {
        let (h, sender) = harness(gated: true)
        playing(h)
        h.listen(from: 0, for: 20)
        h.controller.appDidEnterBackground()
        #expect(await waitUntil { sender.waitingCount == 1 })
        sender.release(stored: false)
        for _ in 0..<10 { await Task.yield() }
        #expect(sender.reports.count == 1)
        h.listen(from: 20, for: 5)
        h.controller.next()
        #expect(await waitUntil { sender.reports.count == 2 })
        #expect(sender.reports[1].report.played == 25)
        sender.release()
    }

    @Test func aSaturatedReporterQueuesTheNextFinalReportInsteadOfLosingIt() async {
        let sender = RecordingListenSender()
        sender.gated = true
        let reporter = ListenReporter(sender: sender)
        let api = ReefAPI(server: PlaybackHarness.server, transport: FakeTransport())
        let clock = ManualClock()
        var records: [ListenRecord] = []
        for index in 0..<7 {
            let record = ListenRecord(track: Track(id: "mc:\(index)", title: "\(index)", artist: "X"), api: api,
                                      startedAt: clock.now + Double(index))
            record.advance(to: 0, at: 0)
            record.advance(to: 5, at: 5)
            records.append(record)
            reporter.report(record, skipped: true, at: clock.now + 100)
        }
        #expect(await waitUntil { sender.waitingCount == ListenReporter.maxInFlight })
        #expect(reporter.waitingCount == 1)
        #expect(sender.reports.count == ListenReporter.maxInFlight)
        sender.release()
        #expect(await waitUntil { sender.reports.count == 7 })
        #expect(sender.reports.last?.report.track.id == "mc:6")
        for _ in 0..<7 { sender.release() }
        #expect(await waitUntil { reporter.inFlight == 0 })
        #expect(reporter.waitingCount == 0)
    }

    @Test func aPlayFromTheOldServerIsReportedThereAfterAServerChange() async throws {
        let (h, sender) = harness()
        playing(h)
        h.listen(from: 0, for: 12)
        let other = ServerAddress("http://b.test")!
        h.controller.serverDidChange(to: ReefAPI(server: other, transport: FakeTransport()))
        #expect(await waitUntil { sender.reports.count == 1 })
        #expect(sender.reports.first?.server == PlaybackHarness.server)
        #expect(sender.reports.first?.report.played == 12)

        // The next play is the new server's.
        playing(h)
        h.listen(from: 0, for: 3)
        h.controller.next()
        #expect(await waitUntil { sender.reports.count == 2 })
        #expect(sender.reports.last?.server == other)
    }

    @Test func aLibraryCopyPlayIsReportedViaTheLibrary() async {
        let (h, sender) = harness()
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        playing(h, [Self.yt])
        h.listen(from: 0, for: 5)
        h.engine.emit(.ended)
        #expect(await waitUntil { sender.reports.count == 1 })
        #expect(sender.reports.first?.report.viaLibrary == true)
        #expect(sender.reports.first?.report.track.id == "aaaaaaaaaa1")
    }

    @Test func repeatOneMakesEachRoundItsOwnPlay() async {
        let (h, sender) = harness()
        playing(h)
        h.controller.setRepeatMode(.one)
        h.listen(from: 0, for: 5)
        h.engine.emit(.ended)
        h.clock.advance(1)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)
        h.listen(from: 0, for: 3)
        h.controller.next()
        #expect(await waitUntil { sender.reports.count == 2 })
        #expect(sender.reports.map(\.report.played) == [5, 3])
        #expect(sender.reports.map(\.report.skipped) == [false, true])
        #expect(sender.reports[0].report.startedAt < sender.reports[1].report.startedAt)
    }

    // MARK: Personalisation

    @Test func personalisationOnlyWhenBothSettingsAreOnAndTheTrackIsYouTubes() async {
        let cases: [(String, StreamPolicy?, Track, Bool)] = [
            ("unknown policy", nil, PlaybackHarness.tracks[0], false),
            ("personalise off", TestPolicies.policy(personalize: false), PlaybackHarness.tracks[0], false),
            ("ytmusic off", TestPolicies.policy(personalize: true, ytMusic: false), PlaybackHarness.tracks[0], false),
            ("not YouTube", TestPolicies.policy(personalize: true), PlaybackHarness.tracks[1], false),
            ("on", TestPolicies.policy(personalize: true), PlaybackHarness.tracks[0], true),
        ]
        for (name, policy, track, expected) in cases {
            let (h, sender) = harness()
            h.controller.updatePolicy(policy, for: PlaybackHarness.server)
            playing(h, [track])
            h.listen(from: 0, for: 25)
            for _ in 0..<10 { await Task.yield() }
            if expected {
                #expect(sender.personalPlays.map(\.id) == ["aaaaaaaaaa1"], "\(name)")
                // A heartbeat per 10 s heard, with the position.
                #expect(sender.personalProgress.map(\.seconds) == [10, 20], "\(name)")
            } else {
                #expect(sender.personalPlays.isEmpty, "\(name)")
                #expect(sender.personalProgress.isEmpty, "\(name)")
            }
        }
    }
}
