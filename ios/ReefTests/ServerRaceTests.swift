import Foundation
import Testing
@testable import Reef

/// Answers from a server the app has moved away from, or from an older request, never replace the latest.
@MainActor
struct ServerRaceTests {
    private let transport = GatedTransport()
    private let old = ServerAddress("https://old.test")!
    private let new = ServerAddress("https://new.test")!

    private func api(_ server: ServerAddress) -> ReefAPI {
        ReefAPI(server: server, transport: transport)
    }

    private static func health(_ source: String) -> String {
        #"{"reef":"ok","sources":["\#(source)"]}"#
    }

    private static func rows(_ id: String) -> String {
        #"[{"id":"nd:\#(id)","title":"\#(id)"}]"#
    }

    private static func ids(_ state: LoadState<[Track]>) -> [String]? {
        guard case .loaded(let tracks) = state else { return nil }
        return tracks.map(\.id)
    }

    private static func isFailed<Value>(_ state: LoadState<Value>) -> Bool {
        guard case .failed = state else { return false }
        return true
    }

    // MARK: - Connection

    @MainActor
    private struct Connection {
        let settings: ServerSettings
        let playback: PlaybackController
        let model: ConnectionModel

        func apply(_ text: String) -> Task<Void, Never> {
            model.draft = text
            return Task {
                await model.apply(settings: settings) { playback.serverDidChange(to: settings.api) }
            }
        }
    }

    private func makeConnection() -> Connection {
        let defaults = UserDefaults(suiteName: "reef-tests-\(UUID().uuidString)")!
        return Connection(settings: ServerSettings(defaults: defaults, transport: transport),
                          playback: PlaybackHarness().controller,
                          model: ConnectionModel(policy: TransportSecurityPolicy(insecureHosts: [])))
    }

    /// Applies old.test, then new.test while the old check is still waiting.
    private func applyOldThenNew(_ connection: Connection) async -> (Task<Void, Never>, Task<Void, Never>) {
        let first = connection.apply("https://old.test")
        #expect(await transport.waitForRequests(1))
        let second = connection.apply("https://new.test")
        #expect(await transport.waitForRequests(2))
        return (first, second)
    }

    @Test func aLateOldHealthDoesNotReplaceTheNewServers() async {
        let connection = makeConnection()
        let (first, second) = await applyOldThenNew(connection)
        #expect(transport.succeed(host: "new.test", path: "/api/health", body: Self.health("new")))
        await second.value
        #expect(transport.succeed(host: "old.test", path: "/api/health", body: Self.health("old")))
        await first.value
        #expect(connection.settings.address == new)
        #expect(connection.model.health == .loaded(ServerHealth(reef: "ok", sources: ["new"])))
    }

    @Test func aLateOldHealthFailureDoesNotReplaceTheNewServers() async {
        let connection = makeConnection()
        let (first, second) = await applyOldThenNew(connection)
        #expect(transport.succeed(host: "new.test", path: "/api/health", body: Self.health("new")))
        await second.value
        #expect(transport.fail(host: "old.test", path: "/api/health"))
        await first.value
        #expect(connection.model.health == .loaded(ServerHealth(reef: "ok", sources: ["new"])))
    }

    @Test func anEarlyOldHealthLeavesTheNewCheckLoading() async {
        let connection = makeConnection()
        let (first, second) = await applyOldThenNew(connection)
        #expect(transport.succeed(host: "old.test", path: "/api/health", body: Self.health("old")))
        await first.value
        #expect(connection.model.health == .loading)
        #expect(transport.fail(host: "new.test", path: "/api/health", status: 503))
        await second.value
        #expect(Self.isFailed(connection.model.health))
    }

    @Test func theCurrentHealthIsShown() async {
        let connection = makeConnection()
        let task = connection.apply("https://new.test")
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "new.test", path: "/api/health", body: Self.health("new")))
        await task.value
        #expect(connection.model.health == .loaded(ServerHealth(reef: "ok", sources: ["new"])))

        let again = connection.apply("https://new.test")
        #expect(await transport.waitForRequests(1))
        #expect(transport.fail(host: "new.test", path: "/api/health", status: 401))
        await again.value
        #expect(Self.isFailed(connection.model.health))
    }

    // MARK: - Search

    private static func ids(_ state: LoadState<SearchResults>) -> [String]? {
        guard case .loaded(.tracks(let tracks)) = state else { return nil }
        return tracks.map(\.id)
    }

    private let songs = SearchRequest(query: "song", source: "nd", filter: .all)

    private func searchOldThenNew(_ model: SearchModel) async -> (Task<Void, Never>, Task<Void, Never>) {
        let request = songs
        let first = Task { await model.runSearch(request, using: api(old)) }
        #expect(await transport.waitForRequests(1))
        let second = Task { await model.runSearch(request, using: api(new)) }
        #expect(await transport.waitForRequests(2))
        return (first, second)
    }

    @Test func lateOldSearchResultsDoNotReplaceTheNewServers() async {
        let model = SearchModel()
        let (first, second) = await searchOldThenNew(model)
        #expect(transport.succeed(host: "new.test", path: "/api/search", body: Self.rows("new1")))
        await second.value
        #expect(transport.succeed(host: "old.test", path: "/api/search", body: Self.rows("old1")))
        await first.value
        #expect(Self.ids(model.state(for: songs, on: new)) == ["nd:new1"])
        #expect(Self.ids(model.state) == ["nd:new1"])
    }

    @Test func aLateOldSearchFailureDoesNotReplaceTheNewResults() async {
        let model = SearchModel()
        let (first, second) = await searchOldThenNew(model)
        #expect(transport.succeed(host: "new.test", path: "/api/search", body: Self.rows("new1")))
        await second.value
        #expect(transport.fail(host: "old.test", path: "/api/search"))
        await first.value
        #expect(Self.ids(model.state(for: songs, on: new)) == ["nd:new1"])
    }

    @Test func anEarlyOldSearchResultLeavesTheNewSearchLoading() async {
        let model = SearchModel()
        let (first, second) = await searchOldThenNew(model)
        #expect(transport.succeed(host: "old.test", path: "/api/search", body: Self.rows("old1")))
        await first.value
        #expect(model.state(for: songs, on: new) == .loading)
        #expect(transport.fail(host: "new.test", path: "/api/search"))
        await second.value
        #expect(Self.isFailed(model.state(for: songs, on: new)))
    }

    @Test func oldSearchResultsAreHiddenOnceTheServerChanges() async {
        let model = SearchModel()
        #expect(model.state(for: SearchRequest(query: "", source: nil, filter: .all), on: new) == .idle)
        let request = songs
        let task = Task { await model.runSearch(request, using: api(old)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "old.test", path: "/api/search", body: Self.rows("old1")))
        await task.value
        #expect(Self.ids(model.state(for: songs, on: old)) == ["nd:old1"])
        #expect(model.state(for: songs, on: new) == .loading)
    }

    // MARK: - Library

    private func answerLibrary(host: String, kept: String, liked: String, newest: Bool = false) {
        #expect(transport.succeed(host: host, path: "/api/history", body: Self.rows(kept), newest: newest))
        #expect(transport.succeed(host: host, path: "/api/likes", body: Self.rows(liked), newest: newest))
    }

    private func loadOldThenNew(_ model: LibraryModel) async -> (Task<Void, Never>, Task<Void, Never>) {
        let first = Task { await model.load(using: api(old)) }
        #expect(await transport.waitForRequests(2))
        let second = Task { await model.load(using: api(new)) }
        #expect(await transport.waitForRequests(4))
        return (first, second)
    }

    @Test func lateOldLibraryRowsDoNotReplaceTheNewServers() async {
        let model = LibraryModel()
        let (first, second) = await loadOldThenNew(model)
        answerLibrary(host: "new.test", kept: "newKept", liked: "newLiked")
        await second.value
        answerLibrary(host: "old.test", kept: "oldKept", liked: "oldLiked")
        await first.value
        #expect(Self.ids(model.kept(on: new)) == ["nd:newKept"])
        #expect(Self.ids(model.liked(on: new)) == ["nd:newLiked"])
    }

    @Test func aLateOldLibraryFailureDoesNotReplaceTheNewRows() async {
        let model = LibraryModel()
        let (first, second) = await loadOldThenNew(model)
        answerLibrary(host: "new.test", kept: "newKept", liked: "newLiked")
        await second.value
        #expect(transport.fail(host: "old.test", path: "/api/history"))
        #expect(transport.fail(host: "old.test", path: "/api/likes"))
        await first.value
        #expect(Self.ids(model.kept(on: new)) == ["nd:newKept"])
        #expect(Self.ids(model.liked(on: new)) == ["nd:newLiked"])
    }

    @Test func oldLibraryRowsAreDroppedAsSoonAsTheServerChanges() async {
        let model = LibraryModel()
        let task = Task { await model.load(using: api(old)) }
        #expect(await transport.waitForRequests(2))
        answerLibrary(host: "old.test", kept: "oldKept", liked: "oldLiked")
        await task.value
        #expect(Self.ids(model.kept(on: old)) == ["nd:oldKept"])
        #expect(model.kept(on: new) == .loading)
        #expect(model.liked(on: new) == .loading)

        let next = Task { await model.load(using: api(new)) }
        #expect(await transport.waitForRequests(2))
        #expect(model.kept == .loading)
        #expect(model.liked == .loading)
        #expect(transport.fail(host: "new.test", path: "/api/history"))
        #expect(transport.succeed(host: "new.test", path: "/api/likes", body: "[]"))
        await next.value
        #expect(Self.isFailed(model.kept(on: new)))
        #expect(model.liked(on: new) == .loaded([]))
    }

    @Test func theLatestOverlappingLibraryLoadWinsWhicheverFinishesFirst() async {
        for latestFinishesFirst in [true, false] {
            let model = LibraryModel()
            let first = Task { await model.load(using: api(new)) }
            #expect(await transport.waitForRequests(2))
            let second = Task { await model.load(using: api(new)) }
            #expect(await transport.waitForRequests(4))
            if latestFinishesFirst {
                answerLibrary(host: "new.test", kept: "latestKept", liked: "latestLiked", newest: true)
                await second.value
                answerLibrary(host: "new.test", kept: "earlierKept", liked: "earlierLiked")
                await first.value
            } else {
                answerLibrary(host: "new.test", kept: "earlierKept", liked: "earlierLiked")
                await first.value
                #expect(model.kept(on: new) == .loading)
                answerLibrary(host: "new.test", kept: "latestKept", liked: "latestLiked")
                await second.value
            }
            #expect(Self.ids(model.kept(on: new)) == ["nd:latestKept"])
            #expect(Self.ids(model.liked(on: new)) == ["nd:latestLiked"])
            #expect(transport.pendingCount == 0)
        }
    }
}
