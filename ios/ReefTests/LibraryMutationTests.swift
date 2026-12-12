import Foundation
import Testing
@testable import Reef

/// Likes and local playlists change only through the server, which a `FixtureServer` plays here.
@MainActor
struct LibraryMutationTests {
    private let transport = InterceptingTransport()
    private var server: FixtureServer { transport.server }
    private var api: ReefAPI { ReefAPI(server: TestServers.fixture, transport: transport) }
    private let here = TestServers.fixture

    private static let tide = Fixtures.searchSongs[0]

    // MARK: - Likes

    @Test func aLikeShowsTheServersEntryEverywhere() async {
        let library = LibraryModel()
        await library.load(using: api)
        #expect(!library.isLiked(Self.tide, on: here))
        await library.setLiked(true, Self.tide, using: api)
        #expect(library.isLiked(Self.tide, on: here))
        #expect(library.liked(on: here).value?.first?.id == Self.tide.id)
        #expect(server.likedIDs.first == Self.tide.id)
        // Another server's view of the same track doesn't borrow this one's answer.
        #expect(!library.isLiked(Self.tide, on: TestServers.other))

        await library.setLiked(false, Self.tide, using: api)
        #expect(!library.isLiked(Self.tide, on: here))
        #expect(!server.likedIDs.contains(Self.tide.id))
        #expect(server.writes.map(\.method) == ["PUT", "DELETE"])
        #expect(library.message == nil)
    }

    @Test func likingBeforeTheListLoadsStillShowsTheAnswer() async {
        let library = LibraryModel()
        await library.setLiked(true, Self.tide, using: api)
        #expect(library.isLiked(Self.tide, on: here))
    }

    @Test func unlikingWhatTheServerNoLongerHasIsNotAnError() async {
        let library = LibraryModel()
        await library.load(using: api)
        let liked = Fixtures.likes[0]
        #expect(library.isLiked(liked, on: here))
        server.edit { _ in }
        transport.failNext("DELETE", "/api/likes/fixLIKE0001", .status(404, ""))
        await library.setLiked(false, liked, using: api)
        #expect(!library.isLiked(liked, on: here))
        #expect(library.message == nil)
    }

    @Test func aLostLikeAnswerReloadsInsteadOfSendingAgain() async {
        let library = LibraryModel()
        await library.load(using: api)
        transport.failNext("PUT", "/api/likes/fixAAAAAAA1", .afterServer(.networkConnectionLost))
        await library.setLiked(true, Self.tide, using: api)
        #expect(server.writes.count == 1)
        #expect(library.message?.contains("Couldn't like") == true)
        // The server did like it: the reload shows that.
        #expect(library.isLiked(Self.tide, on: here))
        #expect(server.requests.last?.path == "/api/likes")
    }

    @Test func aRefusedLikeChangesNothing() async {
        let library = LibraryModel()
        await library.load(using: api)
        let requests = server.requests.count
        transport.failNext("PUT", "/api/likes/fixAAAAAAA1", .status(400, #"{"error":"body id doesn't match the URL"}"#))
        await library.setLiked(true, Self.tide, using: api)
        #expect(!library.isLiked(Self.tide, on: here))
        #expect(library.message?.contains("body id doesn't match") == true)
        #expect(server.requests.count == requests)
    }

    @Test func aLikeAnsweredAfterTheServerChangedIsDropped() async {
        let gated = GatedTransport()
        let old = ReefAPI(server: ServerAddress("https://old.test")!, transport: gated)
        let library = LibraryModel()
        let task = Task { await library.setLiked(true, Self.tide, using: old) }
        #expect(await gated.waitForRequests(1))
        library.serverDidChange()
        #expect(gated.succeed(host: "old.test", path: "/api/likes/fixAAAAAAA1",
                              body: #"{"entry":{"id":"fixAAAAAAA1","title":"Fixture Tide"},"created":true}"#))
        await task.value
        #expect(!library.isLiked(Self.tide, on: ServerAddress("https://old.test")!))
        #expect(library.pendingLikes.isEmpty)
    }

    @Test func placeholdersCanBeNeitherLikedNorAdded() async {
        let library = LibraryModel()
        let store = PlaylistStore()
        let placeholder = Track(id: "pq:0123abcd", title: "Unmatched", artist: "X")
        await library.setLiked(true, placeholder, using: api)
        #expect(await store.add([placeholder], to: Fixtures.roadTripID, using: api) == false)
        #expect(server.writes.isEmpty)
    }

    // MARK: - Playlists

    private func loadedStore() async -> PlaylistStore {
        let store = PlaylistStore()
        await store.loadList(using: api)
        await store.loadDetail(Fixtures.roadTripID, using: api)
        return store
    }

    private func ids(_ store: PlaylistStore, _ id: String = Fixtures.roadTripID) -> [String]? {
        store.detail(id, on: here).value?.tracks.map(\.id)
    }

    @Test func createRenameAddAndDeleteFollowTheServer() async throws {
        let store = await loadedStore()
        let created = try #require(await store.create(named: "  Gym  ", using: api))
        #expect(created.name == "Gym")
        #expect(store.summaries(on: here).value?.first?.id == created.id)

        await store.rename(created.id, to: "Gym Mix", using: api)
        #expect(store.detail(created.id, on: here).value?.name == "Gym Mix")
        #expect(store.summaries(on: here).value?.first { $0.id == created.id }?.name == "Gym Mix")

        #expect(await store.add([Self.tide, Fixtures.monochromeSongs[0]], to: created.id, using: api))
        #expect(ids(store, created.id) == ["fixAAAAAAA1", "mc:42"])
        #expect(store.summaries(on: here).value?.first { $0.id == created.id }?.count == 2)

        #expect(await store.delete(created.id, using: api))
        #expect(store.summaries(on: here).value?.contains { $0.id == created.id } == false)
        #expect(server.playlists.contains { $0.id == created.id } == false)
        #expect(store.message == nil)
        #expect(server.writes.map(\.method) == ["POST", "PATCH", "POST", "DELETE"])
    }

    @Test func removeSendsTheExpectedIdAndShowsTheServersList() async {
        let store = await loadedStore()
        #expect(ids(store) == ["fixAAAAAAA1", "fixAAAAAAA2", "fixKEPT0001"])
        await store.remove(at: 1, from: Fixtures.roadTripID, using: api)
        #expect(ids(store) == ["fixAAAAAAA1", "fixKEPT0001"])
        #expect(server.writes.last?.path == "/api/playlists/\(Fixtures.roadTripID)/tracks/1")
        #expect(server.writes.last?.query == ["id": "fixAAAAAAA2"])
    }

    @Test func aRemoveRefusedBecauseTheListChangedShowsTheNewList() async {
        let store = await loadedStore()
        // Another device puts a new song first: index 1 is now another track.
        server.edit { $0[0].tracks.insert(Fixtures.monochromeSongs[0], at: 0) }
        await store.remove(at: 1, from: Fixtures.roadTripID, using: api)
        #expect(ids(store) == ["mc:42", "fixAAAAAAA1", "fixAAAAAAA2", "fixKEPT0001"])
        #expect(store.message?.contains("changed on another device") == true)
        #expect(server.writes.count == 1)
    }

    @Test func moveSendsTheServersIndexesAndKeepsItsOrder() async {
        let store = await loadedStore()
        await store.move(from: 0, to: 2, in: Fixtures.roadTripID, using: api)
        #expect(ids(store) == ["fixAAAAAAA2", "fixKEPT0001", "fixAAAAAAA1"])
        let body = server.writes.last?.json
        #expect(body?["from"] as? Int == 0 && body?["to"] as? Int == 2)
        #expect(store.message == nil)
    }

    @Test func aMoveOnAListChangedElsewhereShowsTheServersOrder() async {
        let store = await loadedStore()
        server.edit { $0[0].tracks.append(Fixtures.monochromeSongs[0]) }
        await store.move(from: 0, to: 1, in: Fixtures.roadTripID, using: api)
        #expect(ids(store) == ["fixAAAAAAA2", "fixAAAAAAA1", "fixKEPT0001", "mc:42"])
        #expect(store.message?.contains("changed on another device") == true)
    }

    @Test func aLostMoveAnswerReloadsInsteadOfMovingAgain() async {
        let store = await loadedStore()
        transport.failNext("POST", "/move", .afterServer(.networkConnectionLost))
        await store.move(from: 0, to: 1, in: Fixtures.roadTripID, using: api)
        #expect(server.writes.count == 1)
        #expect(ids(store) == ["fixAAAAAAA2", "fixAAAAAAA1", "fixKEPT0001"])
        #expect(store.message?.contains("Couldn't move") == true)
        #expect(!store.busy.contains(Fixtures.roadTripID))
    }

    @Test func aMoveThatNeverArrivedPutsTheRowBack() async {
        let store = await loadedStore()
        transport.failNext("POST", "/move", .beforeServer(.notConnectedToInternet))
        await store.move(from: 0, to: 1, in: Fixtures.roadTripID, using: api)
        #expect(server.writes.isEmpty)
        #expect(ids(store) == ["fixAAAAAAA1", "fixAAAAAAA2", "fixKEPT0001"])
        #expect(store.message?.contains("offline") == true)
    }

    @Test func aLostCreateAnswerShowsWhatTheServerMade() async {
        let store = await loadedStore()
        transport.failNext("POST", "/api/playlists", .afterServer(.timedOut))
        #expect(await store.create(named: "Night", using: api) == nil)
        #expect(server.writes.count == 1)
        #expect(store.summaries(on: here).value?.contains { $0.name == "Night" } == true)
        #expect(store.message?.contains("may have been created") == true, "or a second one gets made")
    }

    @Test func aRefusedCreateSaysOnlyThatItFailed() async {
        let store = await loadedStore()
        #expect(await store.create(named: "Refused", using: api) == nil)
        #expect(store.message?.contains("Couldn't create “Refused”") == true)
        #expect(store.message?.contains("may have been") == false)
        #expect(!store.isCreating)
    }

    @Test func oneWriteAtATimePerPlaylist() async {
        let gated = GatedTransport()
        let gatedAPI = ReefAPI(server: ServerAddress("https://g.test")!, transport: gated)
        let store = PlaylistStore()
        let first = Task { await store.rename("a1b2c3d4", to: "One", using: gatedAPI) }
        #expect(await gated.waitForRequests(1))
        #expect(store.busy.contains("a1b2c3d4"))
        await store.rename("a1b2c3d4", to: "Two", using: gatedAPI)
        #expect(gated.pendingCount == 1)
        #expect(gated.succeed(host: "g.test", path: "/api/playlists/a1b2c3d4",
                              body: #"{"id":"a1b2c3d4","name":"One","tracks":[]}"#))
        await first.value
        #expect(store.detail("a1b2c3d4", on: ServerAddress("https://g.test")!).value?.name == "One")
        #expect(store.busy.isEmpty)
    }

    @Test func aWriteAnsweredAfterTheServerChangedIsDropped() async {
        let gated = GatedTransport()
        let oldServer = ServerAddress("https://old.test")!
        let store = PlaylistStore()
        let task = Task { await store.rename("a1b2c3d4", to: "Old", using: ReefAPI(server: oldServer, transport: gated)) }
        #expect(await gated.waitForRequests(1))
        store.serverDidChange()
        #expect(gated.succeed(host: "old.test", path: "/api/playlists/a1b2c3d4",
                              body: #"{"id":"a1b2c3d4","name":"Old","tracks":[]}"#))
        await task.value
        #expect(store.detail("a1b2c3d4", on: oldServer) == .loading)
        #expect(store.message == nil)
        #expect(gated.pendingCount == 0)
    }

    @Test func aStaleDetailReadDoesNotReplaceAWritesAnswer() async {
        let gated = GatedTransport()
        let host = ServerAddress("https://g.test")!
        let gatedAPI = ReefAPI(server: host, transport: gated)
        let store = PlaylistStore()
        let read = Task { await store.loadDetail("a1b2c3d4", using: gatedAPI) }
        #expect(await gated.waitForRequests(1))
        let write = Task { await store.rename("a1b2c3d4", to: "New", using: gatedAPI) }
        #expect(await gated.waitForRequests(2))
        #expect(gated.succeed(host: "g.test", path: "/api/playlists/a1b2c3d4",
                              body: #"{"id":"a1b2c3d4","name":"New","tracks":[]}"#, newest: true))
        await write.value
        #expect(gated.succeed(host: "g.test", path: "/api/playlists/a1b2c3d4",
                              body: #"{"id":"a1b2c3d4","name":"Old","tracks":[]}"#))
        await read.value
        #expect(store.detail("a1b2c3d4", on: host).value?.name == "New")
    }

    @Test func aDeletedPlaylistSaysSo() async {
        let store = await loadedStore()
        server.edit { $0.removeAll() }
        await store.loadDetail(Fixtures.roadTripID, using: api)
        guard case .failed(let message) = store.detail(Fixtures.roadTripID, on: here) else {
            Issue.record("not failed")
            return
        }
        #expect(message.contains("isn't on the server"))
        // Deleting it again is the same answer: gone.
        #expect(await store.delete(Fixtures.roadTripID, using: api))
    }
}
