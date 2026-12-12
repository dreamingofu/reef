import Foundation
import Testing
@testable import Reef

/// Search's suggestions (debounced, cancelled, fenced by text, source and server, at most three of each kind), its
/// lyrics section (eligibility, dedup against the ordinary results, its own failure and Retry), a new server's fresh
/// start, and how entering the tab treats the keyboard and the tab's pages.
@MainActor
struct SearchSuggestionsTests {
    private let gated = GatedTransport()
    private let host = ServerAddress("https://g.test")!
    private let fixtures = FixtureServer()

    private var gatedAPI: ReefAPI { ReefAPI(server: host, transport: gated) }
    private var fixtureAPI: ReefAPI { ReefAPI(server: TestServers.fixture, transport: FixtureTransport(server: fixtures)) }

    private func makeModel(_ query: String, source: String? = "yt", sleeper: ManualSleeper) -> SearchModel {
        let model = SearchModel(sleeper: sleeper)
        model.query = query
        model.source = source
        return model
    }

    private func suggestRequests() -> [FixtureServer.Request] {
        fixtures.requests.filter { ["/api/suggest", "/api/search", "/api/search/all", "/api/playlists"].contains($0.path) }
    }

    // MARK: - Debounce and cancellation

    @Test func suggestionsWaitForTwoCharactersAndAPause() async {
        let sleeper = ManualSleeper()
        let model = makeModel("R", sleeper: sleeper)
        #expect(model.suggestionRequest(defaultSource: nil, server: TestServers.fixture) == nil)
        // A pasted link opens through /api/link on Return: nothing to suggest.
        model.query = "https://youtu.be/NOMa56y_Was"
        #expect(model.suggestionRequest(defaultSource: nil, server: TestServers.fixture) == nil)

        model.query = " Road "
        let request = model.suggestionRequest(defaultSource: nil, server: TestServers.fixture)
        #expect(request == SuggestionRequest(query: "Road", source: "yt", server: TestServers.fixture))
        let api = fixtureAPI
        let load = Task { await model.loadSuggestions(request, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 1 })
        #expect(sleeper.requested == [.milliseconds(300)])
        #expect(suggestRequests().isEmpty, "nothing is asked before the pause ends")
        #expect(model.suggestions(for: request!) == nil)

        sleeper.fireAll()
        await load.value
        let paths = Set(suggestRequests().map(\.path))
        #expect(paths == ["/api/suggest", "/api/search", "/api/search/all", "/api/playlists"])
        #expect(fixtures.requests.first { $0.path == "/api/search" }?.query == ["q": "Road", "src": "yt"])
        guard let found = model.suggestions(for: request!) else {
            Issue.record("no suggestions")
            return
        }
        #expect(found.pending.isEmpty)
        // At most three of each kind: the fixture suggests four completions and finds three songs.
        #expect(found.queries == ["Road remix", "Road live", "Road acoustic"])
        #expect(found.songs.map(\.id) == Fixtures.searchSongs.prefix(3).map(\.id))
        #expect(found.artists.map(\.route) == [.artist(Fixtures.artistID)])
        // The public catalog's playlist opens YouTube Music's page; the saved one is the listener's own.
        #expect(found.publicPlaylists.map(\.route) == [.remotePlaylist(Fixtures.remotePlaylistID)])
        #expect(found.savedPlaylists.map(\.id) == [Fixtures.roadTripID])
    }

    @Test func atMostThreeOfEachKind() {
        var found = SearchSuggestions()
        let tracks = (1...5).map { Track(id: "nd:t\($0)", title: "T\($0)", artist: "A") }
        found.apply(.songs(tracks), to: "t")
        found.apply(.queries(["t", "T one", "t two", "t three", "t four"]), to: "t")
        found.apply(.saved((1...5).map { PlaylistSummary(id: "p\($0)", name: "Mix \($0)", count: 1) }), to: "mix")
        #expect(found.songs.count == 3)
        // The text itself is no suggestion.
        #expect(found.queries == ["T one", "t two", "t three"])
        #expect(found.savedPlaylists.map(\.id) == ["p1", "p2", "p3"])
        #expect(found.pending == [.catalog])
    }

    @Test func aNewerLoadEndsTheOlderWaitWithoutAskingForIt() async {
        let sleeper = ManualSleeper()
        let model = makeModel("Ro", sleeper: sleeper)
        let api = fixtureAPI
        let older = model.suggestionRequest(defaultSource: nil, server: TestServers.fixture)
        let first = Task { await model.loadSuggestions(older, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 1 })
        model.query = "Road"
        let newer = model.suggestionRequest(defaultSource: nil, server: TestServers.fixture)
        let second = Task { await model.loadSuggestions(newer, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 2 })
        sleeper.fireAll()
        await first.value
        await second.value
        #expect(!suggestRequests().contains { $0.query["q"] == "Ro" }, "the older text is never asked")
        #expect(model.suggestions(for: older!) == nil)
        #expect(model.suggestions(for: newer!)?.savedPlaylists.map(\.id) == [Fixtures.roadTripID])
    }

    @Test func cancellingDuringThePauseAsksNothing() async {
        let sleeper = ManualSleeper()
        let model = makeModel("Road", sleeper: sleeper)
        let request = model.suggestionRequest(defaultSource: nil, server: TestServers.fixture)
        let api = fixtureAPI
        let load = Task { await model.loadSuggestions(request, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 1 })
        load.cancel()
        await load.value
        #expect(sleeper.cancelledCount == 1)
        #expect(suggestRequests().isEmpty)
        #expect(model.suggestions(for: request!) == nil)
    }

    @Test func anOlderAnswerArrivingLateNeverShows() async {
        let sleeper = ManualSleeper()
        let model = makeModel("Ro", source: "nd", sleeper: sleeper)
        let api = gatedAPI
        let older = model.suggestionRequest(defaultSource: nil, server: host)!
        let first = Task { await model.loadSuggestions(older, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 1 })
        sleeper.fireAll()
        #expect(await gated.waitForRequests(4))
        model.query = "Road"
        let newer = model.suggestionRequest(defaultSource: nil, server: host)!
        let second = Task { await model.loadSuggestions(newer, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 1 })
        sleeper.fireAll()
        #expect(await gated.waitForRequests(8))
        // The newer text's songs land first, then every one of the older text's answers.
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: #"[{"id":"nd:new","title":"New"}]"#,
                              newest: true))
        #expect(await waitUntil { model.suggestions(for: newer)?.songs.map(\.id) == ["nd:new"] })
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: #"[{"id":"nd:old","title":"Old"}]"#))
        #expect(gated.succeed(host: "g.test", path: "/api/suggest", body: #"["Ro old"]"#))
        #expect(gated.fail(host: "g.test", path: "/api/search/all"))
        #expect(gated.succeed(host: "g.test", path: "/api/playlists", body: "[]"))
        await first.value
        #expect(model.suggestions(for: older) == nil)
        #expect(model.suggestions(for: newer)?.songs.map(\.id) == ["nd:new"])
        #expect(model.suggestions(for: newer)?.queries == [])
        for path in ["/api/suggest", "/api/search/all", "/api/playlists"] {
            #expect(gated.fail(host: "g.test", path: path))
        }
        await second.value
    }

    @Test func songsShowWithoutWaitingForTheCatalogAndSurviveItsFailure() async {
        let sleeper = ManualSleeper()
        let model = makeModel("Ro", source: "nd", sleeper: sleeper)
        let api = gatedAPI
        let request = model.suggestionRequest(defaultSource: nil, server: host)!
        let load = Task { await model.loadSuggestions(request, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 1 })
        sleeper.fireAll()
        #expect(await gated.waitForRequests(4))
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: #"[{"id":"nd:a","title":"A"}]"#))
        #expect(await waitUntil { model.suggestions(for: request)?.songs.map(\.id) == ["nd:a"] })
        #expect(model.suggestions(for: request)?.pending == [.queries, .catalog, .saved])
        #expect(gated.fail(host: "g.test", path: "/api/search/all", status: 503))
        #expect(gated.fail(host: "g.test", path: "/api/suggest"))
        #expect(gated.fail(host: "g.test", path: "/api/playlists"))
        await load.value
        let found = model.suggestions(for: request)
        #expect(found?.songs.map(\.id) == ["nd:a"])
        #expect(found?.artists == [] && found?.publicPlaylists == [] && found?.savedPlaylists == [])
        #expect(found?.pending.isEmpty == true)
    }

    @Test func suggestionsAreFencedBySourceAndServer() async {
        let sleeper = ManualSleeper()
        let model = makeModel("Road", sleeper: sleeper)
        let api = fixtureAPI
        let request = model.suggestionRequest(defaultSource: nil, server: TestServers.fixture)!
        let load = Task { await model.loadSuggestions(request, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 1 })
        sleeper.fireAll()
        await load.value
        #expect(model.suggestions(for: request) != nil)
        // Another source's songs or another server's answers are not these.
        #expect(model.suggestions(for: SuggestionRequest(query: "Road", source: "mc", server: TestServers.fixture)) == nil)
        #expect(model.suggestions(for: SuggestionRequest(query: "Road", source: "yt", server: TestServers.other)) == nil)
        #expect(model.suggestions(for: SuggestionRequest(query: "Roads", source: "yt", server: TestServers.fixture)) == nil)
        // The picked source is what is asked for; without one, the server's default.
        model.source = nil
        #expect(model.suggestionRequest(defaultSource: "mc", server: TestServers.fixture)?.source == "mc")
        // A request for another server than the API's asks nothing and clears.
        let elsewhere = SuggestionRequest(query: "Road", source: "yt", server: TestServers.other)
        await model.loadSuggestions(elsewhere, using: api)
        #expect(model.suggestions(for: request) == nil)
        #expect(sleeper.requested.count == 1)
    }

    @Test func clearRemovesSuggestionsAtOnceAndDropsThoseOnTheirWay() async {
        let sleeper = ManualSleeper()
        let model = makeModel("Ro", source: "nd", sleeper: sleeper)
        let api = gatedAPI
        let request = model.suggestionRequest(defaultSource: nil, server: host)!
        let load = Task { await model.loadSuggestions(request, using: api) }
        #expect(await waitUntil { sleeper.pendingCount == 1 })
        sleeper.fireAll()
        #expect(await gated.waitForRequests(4))
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: #"[{"id":"nd:a","title":"A"}]"#))
        #expect(await waitUntil { model.suggestions(for: request)?.songs.isEmpty == false })

        model.clear()
        #expect(model.query.isEmpty)
        #expect(model.suggestions(for: request) == nil)
        #expect(model.suggestionRequest(defaultSource: nil, server: host) == nil)
        #expect(gated.succeed(host: "g.test", path: "/api/suggest", body: #"["Ro late"]"#))
        for path in ["/api/search/all", "/api/playlists"] {
            #expect(gated.fail(host: "g.test", path: path))
        }
        await load.value
        #expect(model.suggestions(for: request) == nil)
    }

    @Test func submittingHidesSuggestionsForTheSearchedText() {
        let model = makeModel("Road", sleeper: ManualSleeper())
        #expect(model.suggestionRequest(defaultSource: nil, server: TestServers.fixture) != nil)
        model.submit()
        #expect(model.suggestionRequest(defaultSource: nil, server: TestServers.fixture) == nil)
        model.query = "Road trip"
        #expect(model.suggestionRequest(defaultSource: nil, server: TestServers.fixture)?.query == "Road trip")
        model.submit(suggestion: "Road remix")
        #expect(model.query == "Road remix")
        #expect(model.request(defaultSource: nil).query == "Road remix")
        #expect(model.suggestionRequest(defaultSource: nil, server: TestServers.fixture) == nil)
    }

    // MARK: - Lyrics

    @Test func lyricWordsAreCountedLikeTheServer() {
        #expect(SearchModel.lyricsWordCount("one-two-three") == 3)
        #expect(SearchModel.lyricsWordCount("one !!! two") == 2)
        #expect(SearchModel.lyricsWordCount("don't stop me") == 3)
        #expect(SearchModel.lyricsWordCount("don’t stop") == 2)
        // Every apostrophe the server drops: none of them splits a word into two.
        for apostrophe in ["'", "\u{2018}", "\u{2019}", "\u{2BC}", "`"] {
            #expect(SearchModel.lyricsWordCount("don\(apostrophe)t stop") == 2, "\(apostrophe)")
        }
        // NFKC first: full-width letters and digits are words, a ligature is one.
        #expect(SearchModel.lyricsWordCount("ｏｎｅ ｔｗｏ ３") == 3)
        #expect(SearchModel.lyricsWordCount("ﬁne day") == 2)
        #expect(SearchModel.lyricsWordCount("  café, olé…  2024 ") == 3)
        #expect(SearchModel.lyricsWordCount("하늘 바다 별") == 3)
        #expect(SearchModel.lyricsWordCount("!!! ...") == 0)
    }

    @Test func onlySongSearchesOfThreeWordsLookForLyrics() {
        let words = "first fixture line"
        #expect(SearchModel.searchesLyrics(SearchRequest(query: words, source: "yt", filter: .all)))
        #expect(SearchModel.searchesLyrics(SearchRequest(query: words, source: "yt", filter: .songs)))
        #expect(SearchModel.searchesLyrics(SearchRequest(query: words, source: "mc", filter: .albums)),
                "another source searches songs whatever the filter says")
        #expect(SearchModel.searchesLyrics(SearchRequest(query: words, source: nil, filter: .videos)))
        #expect(!SearchModel.searchesLyrics(SearchRequest(query: words, source: "yt", filter: .videos)))
        #expect(!SearchModel.searchesLyrics(SearchRequest(query: words, source: "yt", filter: .artists)))
        #expect(!SearchModel.searchesLyrics(SearchRequest(query: "first-fixture", source: "yt", filter: .all)))
        #expect(!SearchModel.searchesLyrics(SearchRequest(query: "one !!! two", source: "yt", filter: .all)))
        #expect(!SearchModel.searchesLyrics(SearchRequest(query: "https://music.youtube.com/watch?v=NOMa56y_Was",
                                                          source: "yt", filter: .all)), "a link opens instead")
    }

    @Test func lyricsMatchesLeaveOutWhatTheOrdinaryResultsShow() async {
        let model = SearchModel(sleeper: ManualSleeper())
        let request = SearchRequest(query: "first fixture line", source: "yt", filter: .all)
        let api = fixtureAPI
        await model.runLyricsSearch(request, using: api)
        let call = fixtures.requests.last
        #expect(call?.path == "/api/search/lyrics")
        #expect(call?.query == ["q": "first fixture line", "source": "yt"])
        // Its songs wait for the ordinary results, so none shows and then vanishes.
        #expect(model.lyricsMatches(for: request, on: TestServers.fixture) == .loading)
        await model.runSearch(request, using: api)
        guard case .loaded(let tracks) = model.lyricsMatches(for: request, on: TestServers.fixture) else {
            Issue.record("lyrics not loaded")
            return
        }
        #expect(tracks.map(\.id) == ["fixLYRIC001"])
        // The server's default source: no source parameter.
        let defaultSource = SearchRequest(query: "first fixture line", source: nil, filter: .all)
        await model.runLyricsSearch(defaultSource, using: api)
        #expect(fixtures.requests.last?.query == ["q": "first fixture line"])
    }

    @Test func aLyricsFailureIsItsOwnAndRetries() async {
        let model = SearchModel(sleeper: ManualSleeper())
        let api = fixtureAPI
        let broken = SearchRequest(query: "broken lyric words", source: "yt", filter: .all)
        await model.runSearch(broken, using: api)
        await model.runLyricsSearch(broken, using: api)
        #expect(model.state(for: broken, on: TestServers.fixture).isLoaded, "the ordinary results stand")
        guard case .failed(let message) = model.lyricsMatches(for: broken, on: TestServers.fixture) else {
            Issue.record("no failure")
            return
        }
        #expect(message.contains("Lyrics search didn't answer"))

        let flaky = SearchRequest(query: "flaky lyric words", source: "yt", filter: .all)
        await model.runSearch(flaky, using: api)
        await model.runLyricsSearch(flaky, using: api)
        guard case .failed = model.lyricsMatches(for: flaky, on: TestServers.fixture) else {
            Issue.record("no first failure")
            return
        }
        let searches = fixtures.requests.filter { $0.path == "/api/search/all" }.count
        let retry = model.lyricsRetry
        model.retryLyrics()
        #expect(model.lyricsRetry == retry + 1)
        await model.runLyricsSearch(flaky, using: api)
        #expect(model.lyricsMatches(for: flaky, on: TestServers.fixture)?.value?.map(\.id) == ["fixLYRIC001"])
        #expect(fixtures.requests.filter { $0.path == "/api/search/all" }.count == searches,
                "Retry searches lyrics only")
    }

    @Test func anOlderLyricsAnswerNeverReplacesTheNewer() async {
        let model = SearchModel(sleeper: ManualSleeper())
        let api = gatedAPI
        let old = SearchRequest(query: "old lyric words", source: "nd", filter: .all)
        let new = SearchRequest(query: "new lyric words", source: "nd", filter: .all)
        let first = Task { await model.runLyricsSearch(old, using: api) }
        #expect(await gated.waitForRequests(1))
        let second = Task { await model.runLyricsSearch(new, using: api) }
        #expect(await gated.waitForRequests(2))
        #expect(gated.succeed(host: "g.test", path: "/api/search/lyrics", body: #"[{"id":"nd:new","title":"N"}]"#,
                              newest: true))
        await second.value
        #expect(gated.succeed(host: "g.test", path: "/api/search/lyrics", body: #"[{"id":"nd:old","title":"O"}]"#))
        await first.value
        let ordinary = Task { await model.runSearch(new, using: api) }
        #expect(await gated.waitForRequests(1))
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: "[]"))
        await ordinary.value
        #expect(model.lyricsMatches(for: new, on: host)?.value?.map(\.id) == ["nd:new"])
        #expect(model.lyricsMatches(for: old, on: host) == .loading)
        #expect(model.lyricsMatches(for: new, on: TestServers.other) == .loading)
    }

    // MARK: - Another server

    @Test func anotherServerStartsSearchOverAndDropsTheOldServersAnswers() async {
        let model = SearchModel(sleeper: ManualSleeper())
        model.source = "mc"
        model.query = "fixture words here"
        model.submit()
        let onA = model.request(defaultSource: "yt")
        #expect(onA.source == "mc")
        let api = gatedAPI
        let late = Task { await model.runSearch(onA, using: api) }
        let lateLyrics = Task { await model.runLyricsSearch(onA, using: api) }
        #expect(await gated.waitForRequests(2))

        model.reset()
        // Server B has only YouTube: its default, not A's pick.
        let onB = model.request(defaultSource: "yt")
        #expect(onB.source == "yt")
        #expect(onB.query.isEmpty)
        #expect(model.query.isEmpty && model.filter == .all)
        #expect(model.state(for: onB, on: TestServers.other) == .idle)
        // A's answers arriving now are dropped, even when the listener is back on A.
        #expect(gated.succeed(host: "g.test", path: "/api/search", body: #"[{"id":"mc:1","title":"Late"}]"#))
        #expect(gated.succeed(host: "g.test", path: "/api/search/lyrics", body: #"[{"id":"mc:2","title":"Late"}]"#))
        await late.value
        await lateLyrics.value
        #expect(model.state(for: onA, on: host) == .loading)
        #expect(model.lyricsMatches(for: onA, on: host) == .loading)
        #expect(model.request(defaultSource: "nd").source == "nd")
    }

    // MARK: - Entering the tab

    @Test func theTabBarNeverFocusesTheFieldAndHomesPillDoes() {
        let navigation = AppNavigation()
        navigation.searchPath.routes = [.artist(Fixtures.artistID)]
        navigation.select(.search)
        #expect(navigation.selection == .search)
        #expect(navigation.searchPath.routes.isEmpty, "every entry starts on Search's first page")
        #expect(navigation.searchEntry.takeFocus() == false)
        // Taken once: the first page appearing again after a pushed page leaves the keyboard alone.
        #expect(navigation.searchEntry.takeFocus() == nil)

        navigation.select(.library)
        #expect(navigation.searchEntry.takeFocus() == false, "leaving puts the keyboard away")
        navigation.select(.home)
        #expect(navigation.searchEntry.takeFocus() == nil, "moving between other tabs asks nothing of the field")

        navigation.searchPath.routes = [.album(Fixtures.albumID)]
        navigation.openSearch()
        #expect(navigation.selection == .search)
        #expect(navigation.searchPath.routes.isEmpty)
        #expect(navigation.searchEntry.takeFocus() == true)

        // Back through the tab bar after Home's pill: closed again.
        navigation.select(.home)
        navigation.select(.search)
        #expect(navigation.searchEntry.takeFocus() == false)
    }
}
