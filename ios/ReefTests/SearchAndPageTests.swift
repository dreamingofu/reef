import Foundation
import Testing
@testable import Reef

/// Search routing and staleness, pages that drop answers for a page or server the listener left, Home.
@MainActor
struct SearchAndPageTests {
    private let gated = GatedTransport()
    private let host = ServerAddress("https://g.test")!

    private var gatedAPI: ReefAPI { ReefAPI(server: host, transport: gated) }

    private static func ids(_ state: LoadState<SearchResults>) -> [String]? {
        guard case .loaded(.tracks(let tracks)) = state else { return nil }
        return tracks.map(\.id)
    }

    private static func rows(_ id: String) -> String {
        #"[{"id":"nd:\#(id)","title":"\#(id)"}]"#
    }

    @Test func eachRequestUsesItsRoute() async {
        let server = FixtureServer()
        let api = ReefAPI(server: TestServers.fixture, transport: FixtureTransport(server: server))
        let model = SearchModel()
        let cases: [(SearchRequest, String)] = [
            (SearchRequest(query: "x", source: "yt", filter: .all), "/api/search/all"),
            (SearchRequest(query: "x", source: "yt", filter: .songs), "/api/search?q=x&src=yt"),
            (SearchRequest(query: "x", source: "yt", filter: .videos), "/api/search?filter=videos&q=x"),
            (SearchRequest(query: "x", source: "yt", filter: .artists), "/api/search?filter=artists&q=x"),
            // Filters are YouTube's: another source searches songs, whatever the filter says.
            (SearchRequest(query: "x", source: "mc", filter: .albums), "/api/search?q=x&src=mc"),
            (SearchRequest(query: "x", source: nil, filter: .all), "/api/search?q=x"),
            (SearchRequest(query: "https://youtu.be/NOMa56y_Was", source: "mc", filter: .albums), "/api/link"),
        ]
        for (request, route) in cases {
            await model.runSearch(request, using: api)
            let last = server.requests.last
            let query = last?.query.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&") ?? ""
            let actual = route.contains("?") ? "\(last?.path ?? "")?\(query)" : last?.path ?? ""
            #expect(actual == route, "\(request)")
            #expect(model.state(for: request, on: TestServers.fixture).isLoaded, "\(request)")
        }
        await model.runSearch(cases[3].0, using: api)
        guard case .loaded(.cards(let cards)) = model.state(for: cases[3].0, on: TestServers.fixture) else {
            Issue.record("cards")
            return
        }
        #expect(cards.map(\.route) == [.artist(Fixtures.artistID)])
    }

    @Test func anOlderQueryNeverReplacesTheNewer() async {
        let model = SearchModel()
        let old = SearchRequest(query: "old", source: "nd", filter: .all)
        let new = SearchRequest(query: "new", source: "nd", filter: .all)
        let api = gatedAPI
        let first = Task { await model.runSearch(old, using: api) }
        #expect(await gated.waitForRequests(1))
        let second = Task { await model.runSearch(new, using: api) }
        #expect(await gated.waitForRequests(2))
        #expect(model.state(for: old, on: host) == .loading)
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: Self.rows("new"), newest: true))
        await second.value
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: Self.rows("old")))
        await first.value
        #expect(Self.ids(model.state(for: new, on: host)) == ["nd:new"])
        // The old request's rows are never shown as its own either.
        #expect(model.state(for: old, on: host) == .loading)
    }

    @Test func switchingSourceShowsOnlyTheNewSourcesAnswer() async {
        let model = SearchModel()
        let library = SearchRequest(query: "q", source: "nd", filter: .all)
        let lossless = SearchRequest(query: "q", source: "mc", filter: .all)
        let api = gatedAPI
        let first = Task { await model.runSearch(library, using: api) }
        #expect(await gated.waitForRequests(1))
        let second = Task { await model.runSearch(lossless, using: api) }
        #expect(await gated.waitForRequests(2))
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: Self.rows("fromLibrary")))
        await first.value
        #expect(model.state(for: lossless, on: host) == .loading)
        #expect(model.state(for: library, on: host) == .loading)
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: #"[{"id":"mc:1"}]"#))
        await second.value
        #expect(Self.ids(model.state(for: lossless, on: host)) == ["mc:1"])
    }

    @Test func retryRunsTheSameRequestAgain() async {
        let server = FixtureServer()
        let api = ReefAPI(server: TestServers.fixture, transport: FixtureTransport(server: server))
        let model = SearchModel()
        model.query = " flaky "
        model.submit()
        let request = model.request(defaultSource: "yt")
        #expect(request == SearchRequest(query: "flaky", source: "yt", filter: .all))
        model.filter = .songs
        let songs = model.request(defaultSource: "yt")
        await model.runSearch(songs, using: api)
        guard case .failed(let message) = model.state(for: songs, on: TestServers.fixture) else {
            Issue.record("not failed")
            return
        }
        #expect(message.contains("connection dropped"))
        let before = model.submission
        model.retry()
        #expect(model.submission == before + 1)
        await model.runSearch(songs, using: api)
        #expect(model.state(for: songs, on: TestServers.fixture).isLoaded)
        // The listener's own pick beats the server's default.
        model.source = "mc"
        #expect(model.request(defaultSource: "yt").source == "mc")
    }

    @Test func aPageAnswerForAPageTheListenerLeftIsDropped() async {
        let model = PageModel<AlbumPage>()
        let api = gatedAPI
        let albumA = "MPREb_aaaaaaaa"
        let albumB = "MPREb_bbbbbbbb"
        let first = Task { await model.load(albumA, using: api) { try await $0.album(albumA) } }
        #expect(await gated.waitForRequests(1))
        let second = Task { await model.load(albumB, using: api) { try await $0.album(albumB) } }
        #expect(await gated.waitForRequests(2))
        #expect(gated.succeed(host: "g.test", path: "/api/album/\(albumB)",
                              body: #"{"id":"\#(albumB)","title":"B","tracks":[]}"#))
        await second.value
        #expect(gated.succeed(host: "g.test", path: "/api/album/\(albumA)",
                              body: #"{"id":"\#(albumA)","title":"A","tracks":[]}"#))
        await first.value
        #expect(model.state(for: .init(server: host, id: albumB)).value?.title == "B")
        #expect(model.state(for: .init(server: host, id: albumA)) == .loading)
    }

    @Test func aPageAnswerFromAnotherServerIsDropped() async {
        let model = PageModel<RemotePlaylistPage>()
        let old = ReefAPI(server: ServerAddress("https://old.test")!, transport: gated)
        let list = "PLabcdefghijkl"
        let first = Task { await model.load(list, using: old) { try await $0.remotePlaylist(list) } }
        #expect(await gated.waitForRequests(1))
        let second = Task { await model.load(list, using: gatedAPI) { try await $0.remotePlaylist(list) } }
        #expect(await gated.waitForRequests(2))
        #expect(gated.fail(host: "g.test", path: "/api/playlist/\(list)", status: 404))
        await second.value
        #expect(gated.succeed(host: "old.test", path: "/api/playlist/\(list)", body: #"{"id":"x","tracks":[]}"#))
        await first.value
        guard case .failed(let message) = model.state(for: .init(server: host, id: list)) else {
            Issue.record("not failed")
            return
        }
        #expect(message.contains("Not found"))
    }

    @Test func homeLoadsTheFixtureShelvesAndDropsUnknownOnes() async throws {
        let api = ReefAPI(server: TestServers.fixture, transport: FixtureTransport(server: FixtureServer()))
        let model = HomeModel()
        await model.load(using: api)
        let feed = try #require(model.feed(on: TestServers.fixture).value)
        #expect(feed.shelves.map(\.id) == ["quick", "on_repeat", "mixed", "jump_back", "liked", "top_artists",
                                           "ytm:new-releases", "charts", "moods"])
        guard case .cards(let cards) = feed.shelves[6].content else { Issue.record("cards"); return }
        #expect(cards.count == 4)
        #expect(model.feed(on: TestServers.other) == .loading)
        guard case .seeds(let seeds) = feed.shelves[2].content else { Issue.record("seeds"); return }
        let radio = await model.radio(for: seeds[0], using: api)
        #expect((try? radio?.get())?.map(\.id) == Fixtures.radio.map(\.id))
    }

    /// A cold server is still reading Spotify's playlists: Home asks again a few times instead of waiting for a restart.
    @Test func homeAsksAgainWhileTheServerIsStillFillingIt() async throws {
        let model = HomeModel()
        let api = gatedAPI
        let load = Task { await model.loadUntilReady(using: api, pauses: [.zero, .zero, .zero]) }
        let stale = #"{"stale":true,"shelves":[]}"#
        let charts = #"{"id":"charts","title":"Spotify charts","kind":"tracks","source":"spotify","items":[{"id":"fixSONG0001"}]}"#
        #expect(await gated.waitForRequests(1))
        #expect(gated.succeed(host: "g.test", path: "/api/home", body: stale))
        #expect(await gated.waitForRequests(1))
        #expect(gated.succeed(host: "g.test", path: "/api/home", body: #"{"stale":false,"shelves":[\#(charts)]}"#))
        await load.value
        #expect(model.feed(on: api.server).value?.shelves.map(\.id) == ["charts"])
        #expect(!(await gated.waitForRequests(1, timeout: .milliseconds(50))))
    }

    @Test func homeStopsAskingAfterItsPauses() async {
        let model = HomeModel()
        let api = gatedAPI
        let load = Task { await model.loadUntilReady(using: api, pauses: [.zero]) }
        for _ in 0..<2 {
            #expect(await gated.waitForRequests(1))
            #expect(gated.succeed(host: "g.test", path: "/api/home", body: #"{"stale":true,"shelves":[]}"#))
        }
        await load.value
        #expect(model.feed(on: api.server).value?.stale == true)
    }

    /// Home, Search's tiles and a pull to refresh can all ask at once: the server is asked once, and all get the answer.
    @Test func askingForHomeWhileItIsOnItsWaySharesTheOneRequest() async {
        let model = HomeModel()
        let api = gatedAPI
        let first = Task { await model.load(using: api) }
        #expect(await gated.waitForRequests(1))
        let second = Task { await model.load(using: api) }
        #expect(!(await gated.waitForRequests(2, timeout: .milliseconds(100))))
        while gated.succeed(host: "g.test", path: "/api/home", body: #"{"shelves":[]}"#) {}
        await first.value
        await second.value
        #expect(model.feed(on: host).isLoaded)
        // Answered: the next one asks again.
        let third = Task { await model.load(using: api) }
        #expect(await gated.waitForRequests(1))
        #expect(gated.succeed(host: "g.test", path: "/api/home", body: #"{"stale":true,"shelves":[]}"#))
        await third.value
        #expect(model.feed(on: host).value?.stale == true)
    }

    /// The page that asked went away before the answer: the answer still counts.
    @Test func aPageThatLeavesDoesNotDropHomesAnswer() async {
        let model = HomeModel()
        let api = gatedAPI
        let load = Task { await model.load(using: api) }
        #expect(await gated.waitForRequests(1))
        load.cancel()
        #expect(gated.succeed(host: "g.test", path: "/api/home", body: #"{"shelves":[]}"#))
        await load.value
        #expect(model.feed(on: host).isLoaded)
    }

    /// Another server while the first still owes its answer: both are asked, only the new one counts, and going back
    /// asks again.
    @Test func homesAnswerFromTheOldServerNeverShows() async {
        let other = ServerAddress("https://h.test")!
        let model = HomeModel()
        let old = Task { await model.load(using: gatedAPI) }
        #expect(await gated.waitForRequests(1))
        let new = Task { await model.load(using: ReefAPI(server: other, transport: gated)) }
        #expect(await gated.waitForRequests(2))
        #expect(gated.succeed(host: "g.test", path: "/api/home", body: #"{"shelves":[]}"#))
        await old.value
        #expect(model.feed(on: other) == .loading)
        #expect(gated.succeed(host: "h.test", path: "/api/home", body: #"{"stale":true,"shelves":[]}"#))
        await new.value
        #expect(model.feed(on: other).value?.stale == true)
        #expect(model.feed(on: host) == .loading)
    }

    /// Nobody's page owns the app's load. A return to Home asks at once, even while a filling server is given time;
    /// Search asks again only after a failure.
    @Test func everyTabSharesOneLoadAndAReturnAsksAgain() async {
        let model = HomeModel()
        let api = gatedAPI
        func requests(_ count: Int) async -> Bool {
            _ = await gated.waitForRequests(1, timeout: .milliseconds(100))
            return gated.requests.count == count
        }
        func answered(_ body: String) async {
            #expect(gated.succeed(host: "g.test", path: "/api/home", body: body))
            while model.feed(on: host).isPending { await Task.yield() }
        }
        model.refresh(using: api)
        model.refresh(using: api)
        model.recover(using: api)
        #expect(await requests(1))
        await answered(#"{"stale":true,"shelves":[]}"#)
        model.recover(using: api)
        #expect(await requests(1), "Search has what there is")
        model.refresh(using: api)
        #expect(await requests(2), "without waiting for the next pause")
        #expect(gated.succeed(host: "g.test", path: "/api/home", body: #"{"shelves":[]}"#))

        let failing = HomeModel()
        failing.refresh(using: api)
        #expect(await requests(3))
        #expect(gated.fail(host: "g.test", path: "/api/home"))
        while failing.feed(on: host).isPending { await Task.yield() }
        failing.recover(using: api)
        #expect(await requests(4))
        #expect(failing.feed(on: host) == .loading)
        #expect(gated.succeed(host: "g.test", path: "/api/home", body: #"{"shelves":[]}"#))
    }

    @Test func onlyTheLatestMixTapPlays() async {
        let model = HomeModel()
        let api = gatedAPI
        let seedA = MixSeedFactory.make("fixAAAAAAA1")
        let seedB = MixSeedFactory.make("fixAAAAAAA2")
        let loadHome = Task { await model.load(using: api) }
        #expect(await gated.waitForRequests(1))
        #expect(gated.succeed(host: "g.test", path: "/api/home", body: #"{"shelves":[]}"#))
        await loadHome.value
        let first = Task { await model.radio(for: seedA, using: api) }
        #expect(await gated.waitForRequests(1))
        let second = Task { await model.radio(for: seedB, using: api) }
        #expect(await gated.waitForRequests(2))
        #expect(gated.succeed(host: "g.test", path: "/api/radio/fixAAAAAAA2", body: #"[{"id":"fixRADIO001"}]"#))
        #expect((try? await second.value?.get())?.map(\.id) == ["fixRADIO001"])
        #expect(gated.succeed(host: "g.test", path: "/api/radio/fixAAAAAAA1", body: #"[{"id":"fixRADIO002"}]"#))
        #expect(await first.value == nil)
        #expect(model.loadingMix == nil)
    }
}

enum MixSeedFactory {
    static func make(_ id: String) -> MixSeed {
        let json = #"{"name":"Mix \#(id)","seed":{"id":"\#(id)","title":"Seed"},"with":[]}"#
        return try! JSONDecoder().decode(MixSeed.self, from: Data(json.utf8))
    }
}
