import Foundation
import Testing
@testable import Reef

/// "Download to Android" (single keeps, a page's songs in bounded batches), deleting a kept copy on the Android
/// server, and Search's recent searches. Every write goes to a fake server; nothing touches a real library.
@MainActor
struct DownloadsAndHistoryTests {
    private let transport = InterceptingTransport()
    private var server: FixtureServer { transport.server }
    private var api: ReefAPI { ReefAPI(server: TestServers.fixture, transport: transport) }
    private let here = TestServers.fixture
    private let sleeper = ManualSleeper()

    private static let kept = Fixtures.kept[0]
    private static let tide = Fixtures.searchSongs[0]

    /// `count` distinct YouTube songs.
    private static func songs(_ count: Int, from start: Int = 0) -> [Track] {
        (start..<start + count).map { Track(id: "fx" + String(format: "%09d", $0), title: "Song \($0)", artist: "A") }
    }

    private func batchBodies() -> [[String]] {
        server.writes.filter { $0.path == "/api/download/batch" }.map { request in
            ((request.json?["tracks"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
        }
    }

    private func keepAll(_ model: KeepJobsModel, _ tracks: [Track], key: String = "saved:a1b2c3d4",
                         using api: ReefAPI? = nil) async {
        await model.keepAll(tracks, key: key, using: api ?? self.api, isKept: { _ in false }, canKeep: { _ in true })
    }

    // MARK: - API

    @Test func deleteSendsTheIdOnlyAndReadsTheAnswer() async throws {
        let fake = FakeTransport()
        fake.responses["/api/history/mc%3A42"] = (200, #"{"deleted":true,"id":"mc:42","upgraded_from":"dQw4w9WgXcQ","media_missing":true,"rescanned":false,"still_kept":false,"warning":"Navidrome didn't start a scan."}"#)
        let deletion = try await ReefAPI(server: here, transport: fake).deleteKept("mc:42")
        #expect(deletion == .deleted(KeptDeletion(id: "mc:42", upgradedFrom: "dQw4w9WgXcQ", mediaMissing: true, rescanned: false,
                                         stillKept: false, warning: "Navidrome didn't start a scan.")))
        let request = try #require(fake.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.absoluteString == "http://100.78.71.110:5274/api/history/mc%3A42")
        #expect(request.httpBody == nil)
    }

    @Test func deleteRefusalsAndUnreadableAnswersThrow() async {
        let fake = FakeTransport()
        let api = ReefAPI(server: here, transport: fake)
        fake.responses["/api/history/fixKEPT0001"] = (409, #"{"error":"Another kept song uses the same file.","reason":"shared_media"}"#)
        await #expect(throws: ReefAPIError.server(status: 409, message: "Another kept song uses the same file.", hint: nil)) {
            try await api.deleteKept("fixKEPT0001")
        }
        fake.responses["/api/history/fixKEPT0001"] = (200, #"{"deleted":false,"id":"fixKEPT0001"}"#)
        await #expect(throws: ReefAPIError.self) { try await api.deleteKept("fixKEPT0001") }
        // An answer about another song is never taken for this one.
        fake.responses["/api/history/fixKEPT0001"] = (200, #"{"deleted":true,"id":"fixAAAAAAA1"}"#)
        await #expect(throws: ReefAPIError.self) { try await api.deleteKept("fixKEPT0001") }
        fake.responses["/api/history/fixKEPT0001"] = (200, "not json")
        await #expect(throws: ReefAPIError.self) { try await api.deleteKept("fixKEPT0001") }
    }

    @Test func onlyTheRoutesOwnNotKeptAnswerMeansTheCopyIsGone() async throws {
        let fake = FakeTransport()
        let api = ReefAPI(server: here, transport: fake)
        fake.responses["/api/history/fixKEPT0001"] = (404, #"{"error":"This song isn't kept on the server.","reason":"not_kept"}"#)
        #expect(try await api.deleteKept("fixKEPT0001") == .notKept)
        // A server from before the route: Flask's HTML page.
        fake.responses["/api/history/fixKEPT0001"] = (404, "<!doctype html><title>404 Not Found</title>")
        await #expect(throws: ReefAPIError.httpStatus(404)) { try await api.deleteKept("fixKEPT0001") }
        // Some other JSON 404 (a proxy, another route's error): not this route's word.
        fake.responses["/api/history/fixKEPT0001"] = (404, #"{"error":"Not found"}"#)
        await #expect(throws: ReefAPIError.server(status: 404, message: "Not found", hint: nil)) {
            try await api.deleteKept("fixKEPT0001")
        }
        fake.responses["/api/history/fixKEPT0001"] = (404, #"{"error":"Gone","reason":"something_else"}"#)
        await #expect(throws: ReefAPIError.self) { try await api.deleteKept("fixKEPT0001") }
    }

    @Test(arguments: ["<!doctype html><title>404 Not Found</title>", #"{"error":"Not found"}"#])
    func aServerWithoutTheRouteKeepsTheCopyShownAndSaysSo(body: String) async {
        let library = LibraryModel()
        await library.load(using: api)
        transport.failNext("DELETE", "/api/history/fixKEPT0001", .status(404, body))
        let listed = Track(id: Self.kept.id, title: Self.kept.title, artist: Self.kept.artist, kept: true)
        #expect(!(await library.deleteKept(listed, confirmedOn: here, using: api)))
        #expect(library.isKept(listed, on: here), "still downloaded: nothing says it went")
        #expect(library.kept(on: here).value?.map(\.id) == [Self.kept.id])
        #expect(library.message?.contains("may need an update") == true)
        #expect(library.message?.contains("Nothing was deleted") == true)
        #expect(server.writes.isEmpty, "the refused request never reached the server and wasn't sent again")
        #expect(server.requests.count(where: { $0.path == "/api/history" }) == 1, "a definite refusal isn't read again")
    }

    @Test func aBatchSendsWhatASingleKeepSends() async throws {
        let fake = FakeTransport()
        fake.responses["/api/download/batch"] = (202, #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA1","title":"Fixture Tide","status":"queued"}],"skipped":[{"id":"mc:42","reason":"kept"}]}"#)
        let answer = try await ReefAPI(server: here, transport: fake).keepBatch([Self.tide, Fixtures.monochromeSongs[0]])
        #expect(answer.queued.map(\.trackID) == ["fixAAAAAAA1"])
        #expect(answer.skipped == [.init(id: "mc:42", reason: "kept")])
        let request = try #require(fake.requests.first)
        #expect(request.httpMethod == "POST")
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        let tracks = try #require(body["tracks"] as? [[String: Any]])
        #expect(Set(body.keys) == ["tracks"])
        #expect(tracks.map { Set($0.keys) } == [["id", "title", "channel", "duration"], ["id", "title", "channel", "duration"]])
        #expect(tracks.map { $0["id"] as? String } == ["fixAAAAAAA1", "mc:42"])
        #expect(tracks[0]["channel"] as? String == "Fixture Band")
    }

    @Test(arguments: [
        // A song answered twice (queued and skipped).
        #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA1","status":"queued"}],"skipped":[{"id":"fixAAAAAAA1","reason":"kept"},{"id":"mc:42","reason":"kept"}]}"#,
        // A song not answered at all.
        #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA1","status":"queued"}],"skipped":[]}"#,
        // A skip for a song that wasn't sent.
        #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA1","status":"queued"}],"skipped":[{"id":"fixAAAAAAA9","reason":"kept"}]}"#,
        // A nameless skip.
        #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA1","status":"queued"}],"skipped":[{"id":null,"reason":"invalid"}]}"#,
        // The same job twice.
        #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA1","status":"queued"},{"id":"j1","video_id":"mc:42","status":"queued"}],"skipped":[]}"#,
        // A reason the app doesn't know.
        #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA1","status":"queued"}],"skipped":[{"id":"mc:42","reason":"later"}]}"#,
    ])
    func aBatchAnswerThatDoesNotAnswerEachSongOnceIsUnreadable(body: String) async {
        let fake = FakeTransport()
        fake.responses["/api/download/batch"] = (202, body)
        await #expect(throws: ReefAPIError.self) {
            try await ReefAPI(server: here, transport: fake).keepBatch([Self.tide, Fixtures.monochromeSongs[0]])
        }
    }

    @Test func aPartlyQueuedBatchIsReadAsIs() async throws {
        let fake = FakeTransport()
        fake.responses["/api/download/batch"] = (202, #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA1","status":"queued"}],"skipped":[{"id":"mc:42","reason":"keeping"},{"id":"sp:4PTG3Z6ehGkBFwjybzWkR8","reason":"invalid"}]}"#)
        let catalog = Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "Catalog", artist: "A")
        let answer = try await ReefAPI(server: here, transport: fake)
            .keepBatch([Self.tide, Fixtures.monochromeSongs[0], catalog])
        #expect(answer.queued.map(\.trackID) == ["fixAAAAAAA1"])
        #expect(answer.skipped.map(\.reason) == ["keeping", "invalid"])
    }

    @Test func aMalformedPartitionIsNeverAppliedOrSentAgain() async {
        let model = KeepJobsModel(sleeper: sleeper)
        let tracks = Self.songs(120)
        // The first batch's answer forgets a song: unreadable; jobs are read once, nothing more is sent.
        let partial = (0..<99).map { #"{"id":"j\#($0)","video_id":"\#(tracks[$0].id)","status":"queued"}"# }
        transport.failNext("POST", "/api/download/batch", .status(202, #"{"queued":[\#(partial.joined(separator: ","))],"skipped":[]}"#))
        await keepAll(model, tracks)
        #expect(server.writes.isEmpty)
        #expect(model.visibleJobs(on: here).isEmpty, "nothing of the malformed answer is shown")
        #expect(server.requests.count(where: { $0.path == "/api/jobs" }) == 1)
        let summary = model.batch("saved:a1b2c3d4", on: here)
        #expect(summary?.failed == 100)
        #expect(summary?.notSent == 20)
        #expect(summary?.queued == 0)
    }

    @Test func aBatchAnswerForAnUnsentSongOrInAnotherShapeIsUnreadable() async {
        let fake = FakeTransport()
        let api = ReefAPI(server: here, transport: fake)
        fake.responses["/api/download/batch"] = (202, #"{"queued":[{"id":"j1","video_id":"fixAAAAAAA2","status":"queued"}],"skipped":[]}"#)
        await #expect(throws: ReefAPIError.self) { try await api.keepBatch([Self.tide]) }
        fake.responses["/api/download/batch"] = (202, #"{"queued":3}"#)
        await #expect(throws: ReefAPIError.self) { try await api.keepBatch([Self.tide]) }
        fake.responses["/api/download/batch"] = (400, #"{"error":"at most 100 tracks per batch"}"#)
        await #expect(throws: ReefAPIError.server(status: 400, message: "at most 100 tracks per batch", hint: nil)) {
            try await api.keepBatch([Self.tide])
        }
    }

    // MARK: - A page's songs

    @Test func thePlanSendsEachDownloadableSongOnceAndCountsTheRest() {
        let catalog = Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "Catalog", artist: "A")
        let busy = Self.songs(1, from: 900)[0]
        let tracks = [Self.tide, Self.tide, Self.kept, Fixtures.placeholders[0], catalog, busy,
                      Fixtures.librarySongs[0], Fixtures.searchSongs[1]]
        let plan = KeepJobsModel.plan(tracks, isKept: { $0.id == Self.kept.id || $0.sourceKey == "nd" },
                                      canKeep: { $0.sourceKey != "sp" }, isBusy: { $0.id == busy.id })
        #expect(plan.send.map(\.id) == ["fixAAAAAAA1", "fixAAAAAAA2"])
        #expect(plan.summary == KeepBatchSummary(total: 7, toSend: 2, alreadyKept: 2, inProgress: 1, unsupported: 1,
                                                 unmatched: 1))
    }

    @Test func aBigPageGoesInBatchesOfAHundredOneAfterAnother() async {
        let model = KeepJobsModel(sleeper: sleeper)
        let tracks = Self.songs(250)
        await keepAll(model, tracks + tracks.prefix(10))
        let bodies = batchBodies()
        #expect(bodies.map(\.count) == [100, 100, 50])
        #expect(bodies.flatMap(\.self) == tracks.map(\.id), "each song once, in page order")
        let summary = model.batch("saved:a1b2c3d4", on: here)
        #expect(summary?.isFinished == true)
        #expect(summary?.queued == 250)
        #expect(summary?.text == "Downloading 250 songs to Android")
        #expect(server.jobs.count == 250)
        #expect(model.pending.isEmpty)
        #expect(model.isPolling, "the one poll follows them")
        model.serverDidChange()
    }

    @Test(arguments: zip([100, 101, 1], [[100], [100, 1], [1]]))
    func theHundredSongBoundary(count: Int, expected: [Int]) async {
        let model = KeepJobsModel(sleeper: sleeper)
        await keepAll(model, Self.songs(count))
        #expect(batchBodies().map(\.count) == expected)
        model.serverDidChange()
    }

    @Test func mixedAnswersAreCountedHonestly() async {
        let model = KeepJobsModel(sleeper: sleeper)
        // Running on the server, started by another device: this app doesn't know.
        let elsewhere = KeepJobsModel(sleeper: ManualSleeper())
        await elsewhere.keep(Fixtures.searchSongs[1], using: api)
        elsewhere.serverDidChange()
        let catalog = Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "Catalog", artist: "A")
        // What the app thought downloadable, the server sees otherwise: kept, keeping, can't keep.
        await model.keepAll([Self.tide, Self.kept, Fixtures.searchSongs[1], catalog], key: "public:PLfixtureplaylist01",
                            using: api, isKept: { _ in false }, canKeep: { _ in true })
        #expect(batchBodies() == [[Self.tide.id, Self.kept.id, Fixtures.searchSongs[1].id, catalog.id]])
        let summary = model.batch("public:PLfixtureplaylist01", on: here)
        #expect(summary?.queued == 1)
        #expect(summary?.alreadyKept == 1)
        #expect(summary?.inProgress == 1)
        #expect(summary?.unsupported == 1)
        #expect(summary?.text == "Downloading 1 song to Android · 1 already on Android · 1 already downloading · "
                + "1 can't be downloaded")
        #expect(server.requests.contains { $0.path == "/api/jobs" }, "a running keep it found is followed")
        model.serverDidChange()
    }

    @Test func anUnreadableAnswerIsNeverSentAgainAndStopsTheRest() async {
        let model = KeepJobsModel(sleeper: sleeper)
        transport.failNext("POST", "/api/download/batch", .status(202, #"{"queued":"yes"}"#))
        await keepAll(model, Self.songs(150))
        #expect(transport.server.writes.isEmpty, "the refused batch never reached the server, nothing else was sent")
        let summary = model.batch("saved:a1b2c3d4", on: here)
        #expect(summary?.failed == 100)
        #expect(summary?.notSent == 50)
        #expect(summary?.isFinished == true)
        #expect(model.message?.contains("Couldn't download every song to Android") == true)
        // It may have happened anyway: the server's keeps are read instead of sending again.
        #expect(server.requests.contains { $0.path == "/api/jobs" })
    }

    @Test func aLostBatchAnswerReadsTheServersKeepsInsteadOfSendingAgain() async {
        let model = KeepJobsModel(sleeper: sleeper)
        transport.failNext("POST", "/api/download/batch", .afterServer(.networkConnectionLost))
        await keepAll(model, Self.songs(120))
        #expect(batchBodies().map(\.count) == [100], "one POST, no retry, the rest not sent")
        #expect(server.jobs.count == 100)
        // The refresh found the keeps that did start and follows them.
        #expect(model.job(for: Self.songs(1)[0].id, on: here) != nil)
        #expect(model.isPolling)
        #expect(model.batch("saved:a1b2c3d4", on: here)?.notSent == 20)
        model.serverDidChange()
    }

    @Test func aDefiniteRefusalStopsTheRestWithoutReadingAgain() async {
        let model = KeepJobsModel(sleeper: sleeper)
        transport.failNext("POST", "/api/download/batch", .status(400, #"{"error":"tracks must be a non-empty list"}"#))
        await keepAll(model, Self.songs(130))
        #expect(transport.server.writes.isEmpty)
        #expect(!server.requests.contains { $0.path == "/api/jobs" })
        #expect(model.batch("saved:a1b2c3d4", on: here)?.text == "100 not confirmed · 30 not sent")
    }

    @Test func nothingToSendSendsNothing() async {
        let model = KeepJobsModel(sleeper: sleeper)
        await model.keepAll([Self.kept], key: "k", using: api, isKept: { _ in true }, canKeep: { _ in true })
        #expect(server.writes.isEmpty)
        #expect(model.batch("k", on: here)?.text == "Nothing new to download · 1 already on Android")
    }

    // MARK: - Server changes during a batch

    @Test func aBatchAnsweredAfterLeavingAndComingBackIsDroppedAndTheRestIsNotSent() async {
        let gate = GatedTransport()
        let a = ServerAddress("https://a.test")!
        let apiA = ReefAPI(server: a, transport: gate)
        let model = KeepJobsModel(sleeper: sleeper)
        let tracks = Self.songs(150)
        let batch = Task {
            await model.keepAll(tracks, key: "k", using: apiA, isKept: { _ in false }, canKeep: { _ in true })
        }
        #expect(await gate.waitForRequests(1))
        #expect(model.batch("k", on: a)?.isFinished == false)
        model.serverDidChange()  // A → B
        let refresh = Task { await model.refresh(using: apiA) }  // B → A
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: "/api/jobs", body: "[]"))
        await refresh.value
        let job = #"{"id":"old1","video_id":"\#(tracks[0].id)","status":"queued"}"#
        #expect(gate.succeed(host: "a.test", path: "/api/download/batch", body: #"{"queued":[\#(job)],"skipped":[]}"#))
        await batch.value
        #expect(gate.requests.count(where: { $0.url?.path() == "/api/download/batch" }) == 1, "the rest never sent")
        #expect(model.job(for: tracks[0].id, on: a) == nil, "the old epoch's keep isn't shown")
        #expect(model.batch("k", on: a) == nil)
        #expect(model.pending.isEmpty)
        #expect(!model.isPolling)
    }

    @Test func aSecondTapWhileTheBatchRunsSendsNothing() async {
        let gate = GatedTransport()
        let a = ServerAddress("https://a.test")!
        let apiA = ReefAPI(server: a, transport: gate)
        let model = KeepJobsModel(sleeper: sleeper)
        let first = Task {
            await model.keepAll([Self.tide], key: "k", using: apiA, isKept: { _ in false }, canKeep: { _ in true })
        }
        #expect(await gate.waitForRequests(1))
        await model.keepAll([Self.tide], key: "k", using: apiA, isKept: { _ in false }, canKeep: { _ in true })
        #expect(gate.requests.count == 1)
        #expect(model.pending == [Self.tide.id])
        #expect(gate.succeed(host: "a.test", path: "/api/download/batch", body: #"{"queued":[],"skipped":[{"id":"fixAAAAAAA1","reason":"kept"}]}"#))
        await first.value
        #expect(model.batch("k", on: a)?.alreadyKept == 1)
    }

    // MARK: - Deleting a kept copy

    private func wired() -> (LibraryModel, KeepJobsModel) {
        let library = LibraryModel()
        let jobs = KeepJobsModel(sleeper: sleeper)
        library.onKeptDeleted = { ids, server in jobs.keptCopyDeleted(ids, on: server) }
        return (library, jobs)
    }

    @Test func aDeletedCopyIsGoneEverywhereAndCanBeDownloadedAgain() async {
        let (library, jobs) = wired()
        await library.load(using: api)
        // A list sent before the delete still says "kept".
        let listed = Track(id: Self.kept.id, title: Self.kept.title, artist: Self.kept.artist, kept: true)
        #expect(library.isKept(listed, on: here))

        #expect(await library.deleteKept(listed, confirmedOn: here, using: api))
        #expect(server.writes.map(\.method) == ["DELETE"])
        #expect(server.writes.first?.path == "/api/history/fixKEPT0001")
        #expect(server.keptIDs.isEmpty)
        #expect(library.kept(on: here).value?.isEmpty == true, "the kept list was read again")
        #expect(!library.isKept(listed, on: here))
        #expect(library.message == nil)
        #expect(library.pendingDelete == nil)

        // Download is offered and works again; once done, it is kept again.
        await jobs.keep(listed, using: api)
        #expect(jobs.job(for: listed.id, on: here)?.status == .queued)
        #expect(server.jobs.count == 1)
        jobs.serverDidChange()
    }

    @Test func aDeleteForgetsTheFinishedKeep() async {
        let (library, jobs) = wired()
        await jobs.keep(Self.tide, using: api)
        for _ in 0..<2 {
            for _ in 0..<200 where sleeper.pendingCount == 0 && jobs.isPolling { await Task.yield() }
            sleeper.fireAll()
        }
        #expect(await waitUntil { jobs.job(for: Self.tide.id, on: here)?.status == .done })
        #expect(jobs.visibleJobs(on: here).count == 1)
        await library.load(using: api)
        #expect(library.isKept(Self.tide, on: here))

        #expect(await library.deleteKept(Self.tide, confirmedOn: here, using: api))
        #expect(jobs.job(for: Self.tide.id, on: here) == nil)
        #expect(jobs.visibleJobs(on: here).isEmpty, "\"Saved on Android\" isn't shown for a deleted copy")
        #expect(!library.isKept(Self.tide, on: here))
    }

    @Test func aConfirmationForAnotherServerSendsNothing() async {
        let library = LibraryModel()
        #expect(!(await library.deleteKept(Self.kept, confirmedOn: TestServers.other, using: api)))
        #expect(server.writes.isEmpty)
        #expect(library.message?.contains("server changed") == true)
    }

    @Test func aFailedDeleteKeepsTheCopyAndSaysWhy() async {
        let transport = InterceptingTransport(server: FixtureServer(failNextDelete: true))
        let api = ReefAPI(server: here, transport: transport)
        let library = LibraryModel()
        await library.load(using: api)
        #expect(!(await library.deleteKept(Self.kept, confirmedOn: here, using: api)))
        #expect(library.message?.hasPrefix("Couldn't delete “Kept Fixture” from Android.") == true)
        #expect(library.message?.contains("Nothing was deleted") == true)
        #expect(library.isKept(Self.kept, on: here))
        #expect(transport.server.keptIDs == [Self.kept.id])
        // A 500 may have done something: the kept list is read again, the delete never sent again.
        #expect(transport.server.writes.count == 1)
        #expect(transport.server.requests.count(where: { $0.path == "/api/history" }) == 2)
    }

    @Test func aRefusedDeleteIsNotReadAgain() async {
        let library = LibraryModel()
        await library.load(using: api)
        transport.failNext("DELETE", "/api/history/fixKEPT0001",
                           .status(409, #"{"error":"This song's file isn't one Reef saved in its own folder, so Reef won't delete it.","reason":"not_owned"}"#))
        #expect(!(await library.deleteKept(Self.kept, confirmedOn: here, using: api)))
        #expect(library.message?.contains("isn't one Reef saved") == true)
        #expect(library.isKept(Self.kept, on: here))
        #expect(server.requests.count(where: { $0.path == "/api/history" }) == 1)
    }

    @Test func aLostDeleteAnswerReadsTheListInsteadOfSendingAgain() async {
        let library = LibraryModel()
        await library.load(using: api)
        transport.failNext("DELETE", "/api/history/fixKEPT0001", .afterServer(.networkConnectionLost))
        #expect(!(await library.deleteKept(Self.kept, confirmedOn: here, using: api)))
        #expect(server.writes.count == 1)
        #expect(server.keptIDs.isEmpty)
        #expect(library.kept(on: here).value?.isEmpty == true, "the list shows what the server did")
        #expect(!library.isKept(Self.kept, on: here))
    }

    @Test func aCopyAlreadyGoneIsShownGone() async {
        let library = LibraryModel()
        let unkept = Track(id: Self.tide.id, title: Self.tide.title, artist: Self.tide.artist, kept: true)
        #expect(await library.deleteKept(unkept, confirmedOn: here, using: api))
        #expect(!library.isKept(unkept, on: here))
        #expect(library.message == nil)
    }

    @Test func deletesGoOneAtATime() async {
        let gate = GatedTransport()
        let a = ServerAddress("https://a.test")!
        let apiA = ReefAPI(server: a, transport: gate)
        let library = LibraryModel()
        let first = Task { await library.deleteKept(Self.kept, confirmedOn: a, using: apiA) }
        #expect(await gate.waitForRequests(1))
        #expect(library.pendingDelete == Self.kept.id)
        #expect(!(await library.deleteKept(Self.tide, confirmedOn: a, using: apiA)))
        #expect(gate.requests.count == 1)
        #expect(gate.succeed(host: "a.test", path: "/api/history/fixKEPT0001", body: #"{"deleted":true,"id":"fixKEPT0001"}"#))
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "a.test", path: "/api/history", body: "[]"))
        #expect(await first.value)
        #expect(library.pendingDelete == nil)
    }

    @Test func aDeleteAnsweredAfterAServerChangeIsDropped() async {
        let gate = GatedTransport()
        let a = ServerAddress("https://a.test")!
        let apiA = ReefAPI(server: a, transport: gate)
        let library = LibraryModel()
        let delete = Task { await library.deleteKept(Self.kept, confirmedOn: a, using: apiA) }
        #expect(await gate.waitForRequests(1))
        library.serverDidChange()
        #expect(gate.succeed(host: "a.test", path: "/api/history/fixKEPT0001", body: #"{"deleted":true,"id":"fixKEPT0001"}"#))
        #expect(!(await delete.value))
        let stale = Track(id: Self.kept.id, title: "x", artist: "y", kept: true)
        #expect(library.isKept(stale, on: a), "nothing of the old epoch publishes")
        #expect(gate.requests.count == 1)
    }

    @Test func anUpgradeStillKeepingTheSongLeavesItKept() async {
        let fake = FakeTransport()
        fake.responses["/api/history/dQw4w9WgXcQ"] = (200, #"{"deleted":true,"id":"dQw4w9WgXcQ","still_kept":true}"#)
        fake.responses["/api/history"] = (200, #"[{"id":"mc:42","title":"Lossless"}]"#)
        let api = ReefAPI(server: here, transport: fake)
        let library = LibraryModel()
        let song = Track(id: "dQw4w9WgXcQ", title: "Song", artist: "A", kept: true)
        #expect(await library.deleteKept(song, confirmedOn: here, using: api))
        #expect(library.isKept(song, on: here), "the server says a lossless copy still keeps it")
    }

    // MARK: - Recent searches

    private func freshDefaults() -> UserDefaults {
        let name = "reef.tests.history.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func recentSearchesAreTrimmedNewestFirstAndOncePerText() {
        let history = SearchHistory(defaults: freshDefaults())
        history.record("  Tide  ", on: here)
        history.record("current", on: here)
        history.record("", on: here)
        history.record("   ", on: here)
        history.record("TIDE", on: here)
        #expect(history.entries(on: here) == ["TIDE", "current"])
    }

    @Test func recentSearchesAreBoundedAndPersisted() {
        let defaults = freshDefaults()
        let history = SearchHistory(defaults: defaults)
        for n in 0..<30 {
            history.record("query \(n)", on: here)
        }
        #expect(history.entries(on: here).count == SearchHistory.limit)
        #expect(history.entries(on: here).first == "query 29")
        #expect(history.entries(on: here).last == "query 10")
        // Another launch reads the same list.
        #expect(SearchHistory(defaults: defaults).entries(on: here) == history.entries(on: here))
    }

    @Test func eachServerHasItsOwnRecentSearches() {
        let defaults = freshDefaults()
        let history = SearchHistory(defaults: defaults)
        history.record("on a", on: here)
        history.record("on b", on: TestServers.other)
        #expect(history.entries(on: here) == ["on a"])
        #expect(history.entries(on: TestServers.other) == ["on b"])
        history.clear(on: here)
        #expect(history.entries(on: here).isEmpty)
        #expect(SearchHistory(defaults: defaults).entries(on: TestServers.other) == ["on b"])
    }

    @Test func oneCanBeForgottenAndTypedTextFindsMatches() {
        let history = SearchHistory(defaults: freshDefaults())
        for text in ["deep one", "tide", "Riptide", "tidal wave", "shore"] {
            history.record(text, on: here)
        }
        #expect(history.matches("TID", on: here) == ["tidal wave", "Riptide", "tide"])
        #expect(history.matches("tid", on: here, limit: 2) == ["tidal wave", "Riptide"])
        history.remove("RIPTIDE", on: here)
        #expect(history.entries(on: here) == ["shore", "tidal wave", "tide", "deep one"])
        #expect(history.matches("nothing", on: here).isEmpty)
    }

    @Test func linksOtherThanYouTubeAndCredentialsAreNeverRecorded() {
        let history = SearchHistory(defaults: freshDefaults())
        history.record("https://youtu.be/dQw4w9WgXcQ", on: here)
        history.record("https://user:secret@music.youtube.com/watch?v=dQw4w9WgXcQ", on: here)
        history.record("https://example.com/watch?token=abc", on: here)
        history.record("me@example.com", on: here)
        history.record("line\nbreak", on: here)
        history.record(String(repeating: "a", count: SearchHistory.maxLength + 1), on: here)
        #expect(history.entries(on: here) == ["https://youtu.be/dQw4w9WgXcQ"])
    }

    @Test func onlySubmittedSearchesAreRecorded() {
        let history = SearchHistory(defaults: freshDefaults())
        let model = SearchModel(sleeper: sleeper)
        model.query = "ti"
        model.query = "tid"
        model.query = "tide "
        #expect(history.entries(on: here).isEmpty, "typing records nothing")
        model.submit(recordingIn: history, on: here)
        #expect(model.submittedQuery == "tide")
        model.retry()
        model.submit(suggestion: "tide remix", recordingIn: history, on: here)
        #expect(model.submittedQuery == "tide remix")
        model.submit()  // without a history (as before): nothing recorded
        #expect(history.entries(on: here) == ["tide remix", "tide"])
        // Searching a recent search again keeps the source and filter as they were.
        model.source = "mc"
        model.submit(suggestion: "tide", recordingIn: history, on: here)
        #expect(model.source == "mc")
        #expect(history.entries(on: here) == ["tide", "tide remix"])
    }
}
