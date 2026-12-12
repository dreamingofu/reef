import Foundation
import Testing
@testable import Reef

/// Keeps run on the server; the app follows them with one bounded poll.
@MainActor
struct KeepJobsTests {
    private let transport = InterceptingTransport()
    private let sleeper = ManualSleeper()
    private var api: ReefAPI { ReefAPI(server: TestServers.fixture, transport: transport) }
    private static let lossless = Fixtures.monochromeSongs[0]

    /// Lets the poll task reach its next sleep (or end).
    private func settle(_ model: KeepJobsModel) async {
        for _ in 0..<200 where sleeper.pendingCount == 0 && model.isPolling {
            await Task.yield()
        }
    }

    @Test func aKeepIsFollowedUntilItIsDoneThenThePollStops() async {
        let model = KeepJobsModel(sleeper: sleeper)
        var finished = 0
        model.onKeepFinished = { _ in finished += 1 }
        await model.keep(Self.lossless, using: api)
        #expect(model.job(for: "mc:42", on: TestServers.fixture)?.status == .queued)
        #expect(model.isPolling)
        await settle(model)
        #expect(sleeper.requested == [KeepJobsModel.interval])

        sleeper.fireAll()
        await settle(model)
        #expect(model.job(for: "mc:42", on: TestServers.fixture)?.status == .downloading)
        #expect(model.job(for: "mc:42", on: TestServers.fixture)?.percent == 50)

        sleeper.fireAll()
        await settle(model)
        #expect(model.job(for: "mc:42", on: TestServers.fixture)?.status == .done)
        #expect(finished == 1)
        #expect(!model.isPolling)
        #expect(sleeper.pendingCount == 0)
        #expect(transport.server.keptIDs.first == "mc:42")
        // Finished keeps this app started stay listed.
        #expect(model.visibleJobs(on: TestServers.fixture).map(\.trackID) == ["mc:42"])
        #expect(transport.server.requests.count(where: { $0.path == "/api/jobs" }) == 2)
    }

    @Test func aSecondKeepFollowsTheRunningOne() async {
        let model = KeepJobsModel(sleeper: sleeper)
        await model.keep(Self.lossless, using: api)
        await model.keep(Self.lossless, using: api)
        #expect(model.visibleJobs(on: TestServers.fixture).count == 1)
        #expect(transport.server.jobs.count == 1)
        #expect(model.message == nil)
    }

    @Test func keepingAKeptTrackSaysSo() async {
        let model = KeepJobsModel(sleeper: sleeper)
        await model.keep(Fixtures.kept[0], using: api)
        #expect(model.message?.contains("already in your library") == true)
        #expect(!model.isPolling)
    }

    @Test func aLostKeepAnswerReadsTheServersKeepsInsteadOfSendingAgain() async {
        let model = KeepJobsModel(sleeper: sleeper)
        transport.failNext("POST", "/api/download", .afterServer(.networkConnectionLost))
        await model.keep(Self.lossless, using: api)
        #expect(transport.server.writes.count == 1)
        #expect(model.message?.contains("Couldn't keep") == true)
        // The keep did start; the refresh found it and follows it.
        #expect(model.job(for: "mc:42", on: TestServers.fixture) != nil)
        #expect(model.isPolling)
    }

    @Test func changingServerStopsThePoll() async {
        let model = KeepJobsModel(sleeper: sleeper)
        await model.keep(Self.lossless, using: api)
        await settle(model)
        #expect(sleeper.pendingCount == 1)
        model.serverDidChange()
        #expect(!model.isPolling)
        // Let the cancelled sleep end; nothing more is asked of the old server.
        for _ in 0..<50 { await Task.yield() }
        sleeper.fireAll()
        for _ in 0..<50 { await Task.yield() }
        #expect(transport.server.requests.count(where: { $0.path == "/api/jobs" }) == 0)
        #expect(model.visibleJobs(on: TestServers.fixture).isEmpty)
    }

    @Test func failingPollsSlowDownThenGiveUp() async {
        let model = KeepJobsModel(sleeper: sleeper)
        await model.keep(Self.lossless, using: api)
        for _ in 0..<KeepJobsModel.maxFailures {
            transport.failNext("GET", "/api/jobs", .beforeServer(.cannotConnectToHost))
        }
        for _ in 0..<KeepJobsModel.maxFailures {
            await settle(model)
            sleeper.fireAll()
        }
        await settle(model)
        #expect(!model.isPolling)
        #expect(sleeper.requested == [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)])
        #expect(model.message?.contains("Lost track of your keeps") == true)
    }
}
