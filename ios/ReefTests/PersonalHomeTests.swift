import Foundation
import Testing
@testable import Reef

/// What Home makes of the server's feed: the listener's own shelves only, in Home's order, no song twice, and the one
/// artist it opens up.
@MainActor
struct PersonalHomeTests {
    private static let artistID = "UCfixtureartist000000001"
    private static let otherID = "UCfixtureartist000000002"
    private static let thirdID = "UCfixtureartist000000003"
    private static let fourthID = "UCfixtureartist000000004"

    // MARK: - Feeds

    private func feed(_ shelves: String...) throws -> HomeFeed {
        try JSONDecoder().decode(HomeFeed.self, from: Data(#"{"shelves":[\#(shelves.joined(separator: ","))]}"#.utf8))
    }

    /// `ids` are eleven characters, as YouTube's are, or carry their source's prefix.
    private func songs(_ id: String, _ ids: String..., extra: String = "") -> String {
        let items = ids.map { #"{"id":"\#($0)","title":"Title \#($0)","channel":"Band"}"# }.joined(separator: ",")
        return #"{"id":"\#(id)","title":"\#(id)","kind":"tracks","items":[\#(items)]\#(extra)}"#
    }

    private let stations = """
    {"id":"mixed","title":"Mixed for you","kind":"seeds","items":[
      {"name":"Band","seed":{"id":"seedsong001","title":"S"},"with":["Trio"]},
      {"name":"Band again","seed":{"id":"seedsong001","title":"S"},"with":[]},
      {"name":" ","seed":{"id":"seedsong002","title":"S"},"with":[]}]}
    """

    private let artists = """
    {"id":"top_artists","title":"Your top artists","kind":"artists","items":[
      {"name":"No Page","id":null,"count":9,"cover_id":null},
      {"name":"Band","id":"\(artistID)","count":8,"cover_id":"seedsong001"},
      {"name":"Trio","id":"\(otherID)","count":2,"cover_id":null},
      {"name":"band","id":null,"count":1,"cover_id":null}]}
    """

    /// What the owner saw under their own shelves, and everything else Home leaves to Search.
    private var provided: [String] {
        [songs("quick", "chartsong03", extra: #","playlist_id":"PLfixturecharts0001""#),
         songs("charts", "chartsong01", extra: #","source":"spotify","playlist_id":"37i9dQZEVXbMDoHDwVN2tF""#),
         // A server from before charts named their source.
         songs("charts", "chartsong02", extra: #","playlist_id":"PLfixturecharts0001""#),
         songs("ytm:quick-picks", "ytmsong0001", extra: #","source":"ytmusic""#),
         // Reef's own id, somebody else's shelf.
         songs("quick", "ytmsong0002", extra: #","source":"ytmusic""#),
         #"{"id":"ytm:mixed","title":"Mixed for you","kind":"cards","source":"ytmusic","items":["#
            + #"{"type":"playlist","id":"PLfixtureplaylist01","title":"Waves"},"#
            + #"{"type":"album","id":"MPREfixturealbum09","title":"Generic"}]}"#,
         #"{"id":"liked","title":"Liked songs","kind":"cards","items":["#
            + #"{"type":"playlist","id":"PLfixtureplaylist01","title":"Waves"}]}"#,
         #"{"id":"moods","title":"Moods & genres","kind":"moods","items":[{"label":"Chill","query":"Chill"}]}"#]
    }

    private func decodeFeed(_ shelves: [String]) throws -> HomeFeed {
        try JSONDecoder().decode(HomeFeed.self, from: Data(#"{"shelves":[\#(shelves.joined(separator: ","))]}"#.utf8))
    }

    private func ids(_ home: PersonalHome, _ shelf: PersonalHome.Shelf.ID) -> [String]? {
        home.shelves.first { $0.id == shelf }?.tracks?.map(\.id)
    }

    private func page(id: String = artistID, channel: String? = nil, albums: String = "", singles: String = "",
                      related: String = "", blocked: Bool = false) throws -> ArtistPage {
        let json = """
        {"id":"\(id)","channel_id":\(channel.map { "\"\($0)\"" } ?? "null"),"name":"Band","songs":[{"id":"pagesong001"}],
         "videos":[{"id":"pagevideo01"}],"songs_playlist_id":"PLfixtureplaylist01",
         "albums":[\(albums)],"singles":[\(singles)],"related":[\(related)],"blocked":\(blocked)}
        """
        return try JSONDecoder().decode(ArtistPage.self, from: Data(json.utf8))
    }

    // MARK: - The listener's shelves and their order

    @Test func mixesLeadAndTheSongShelvesKeepTheirOrder() throws {
        let home = PersonalHome(feed: try feed(
            songs("quick", "quicksong01", "quicksong02"), songs("on_repeat", "repeats0001"), stations,
            songs("jump_back", "backsong001"), songs("liked", "likedsong01", "likedsong02", "likedsong03"), artists))
        #expect(home.shelves.map(\.id) == [.mixes, .started, .listening, .onRepeat, .jumpBack, .topArtists])
        #expect(home.shelves.map(\.title) == ["Your top mixes", "To get you started", "Start listening", "On repeat",
                                              "Jump back in", "Your favorite artists"])
        #expect(ids(home, .started) == ["quicksong01", "quicksong02"], "the server's order: the first song stays first")
        #expect(ids(home, .listening) == ["likedsong01", "likedsong02", "likedsong03"])
        guard case .covers = home.shelves[1].content, case .songs = home.shelves[2].content else {
            Issue.record("covers lead, rows follow")
            return
        }
        #expect(home.shelves[2].subtitle == "Based on your likes")
    }

    @Test func nothingButTheListenersOwnShelvesEverShows() throws {
        let own = [songs("quick", "quicksong01"), songs("liked", "likedsong01"), stations, artists]
        let mixed = PersonalHome(feed: try decodeFeed(provided + own + provided))
        #expect(mixed == PersonalHome(feed: try decodeFeed(own)), "the rest changes nothing, wherever it stands")
        for filter in HomeFilter.allCases {
            let shown = mixed.shelves.filter(filter.holds).compactMap(\.tracks).joined().map(\.id)
            #expect(Set(shown).isSubset(of: ["quicksong01", "likedsong01"]), "\(filter)")
        }
        #expect(HomeFilter.available(in: mixed) == [.all, .songs, .mixes, .artists])
    }

    @Test func aFeedOfChartsAndMoodsIsAColdStartNotHome() throws {
        let feed = try decodeFeed(provided)
        let home = PersonalHome(feed: feed)
        #expect(home.shelves.isEmpty)
        #expect(home.seed == nil)
        #expect(HomeFilter.available(in: home) == [.all])
        #expect(feed.shelves.contains { $0.id == "moods" }, "Search still has them")
        #expect(PersonalHome(feed: nil).shelves.isEmpty)
        #expect(PersonalHome(feed: try self.feed(songs("quick"), songs("liked"))).shelves.isEmpty, "empty shelves don't count")
    }

    @Test func aPersonalSongCountsWhateverItsSource() throws {
        let home = PersonalHome(feed: try feed(songs("quick", "nd:1", "ytmsong0001", "mc:6", "sc:12")))
        #expect(ids(home, .started) == ["nd:1", "ytmsong0001", "mc:6", "sc:12"])
    }

    @Test(arguments: [(["on_repeat", "jump_back", "liked"], "on_repeat"), (["jump_back", "liked"], "jump_back"),
                      (["liked"], "liked")])
    func withoutPicksTheStrongestShelfLeads(shelves: [String], lead: String) throws {
        let home = PersonalHome(feed: try decodeFeed(shelves.map { songs($0, "\($0)-songs00".filter { $0 != "_" }.prefix(11) + "") }))
        #expect(home.shelves.first?.id == .started)
        #expect(home.shelves.first?.tracks?.first?.title.contains(lead.filter { $0 != "_" }.prefix(5)) == true)
        #expect(Set(home.shelves.map(\.id)).count == home.shelves.count)
        #expect(home.shelves.compactMap(\.tracks).joined().count == shelves.count, "each once: none moved and shown again")
    }

    @Test func aShortSessionIsFilledFromTheRestOfTheListening() throws {
        let home = PersonalHome(feed: try feed(songs("quick", "quicksong01"), songs("liked", "likedsong01"),
                                               songs("on_repeat", "repeats0001", "repeats0002", "repeats0003"),
                                               songs("jump_back", "backsong001")))
        #expect(ids(home, .listening) == ["likedsong01", "repeats0001", "repeats0002", "repeats0003"])
        #expect(home.shelves.first { $0.id == .listening }?.subtitle == "Based on your likes and replays")
        #expect(home.shelves.map(\.id) == [.started, .listening, .jumpBack], "what it took isn't shown again")
    }

    @Test func noSongStandsOnHomeTwice() throws {
        let home = PersonalHome(feed: try feed(
            songs("quick", "quicksong01", "sharedsong1", "quicksong01"),
            songs("liked", "sharedsong1", "likedsong01", "likedsong02", "likedsong03"),
            songs("on_repeat", "likedsong01", "repeats0001"), songs("jump_back", "repeats0001", "likedsong02")))
        #expect(ids(home, .started) == ["quicksong01", "sharedsong1"])
        #expect(ids(home, .listening) == ["likedsong01", "likedsong02", "likedsong03"])
        #expect(ids(home, .onRepeat) == ["repeats0001"])
        #expect(ids(home, .jumpBack) == nil, "nothing new in it")
        // The same recording saved from another source is the same song.
        let copies = PersonalHome(feed: try feed(
            #"{"id":"quick","kind":"tracks","items":[{"id":"quicksong01","title":"Tide","channel":"Band"}]}"#,
            #"{"id":"liked","kind":"tracks","items":[{"id":"nd:7","title":"tide","channel":"BAND"},{"id":"nd:8","title":"","channel":""},{"id":"nd:9","title":"","channel":""}]}"#))
        #expect(ids(copies, .listening) == ["nd:8", "nd:9"], "songs without a name are never taken for one another")
    }

    @Test func stationsAndArtistsAreRealAndEachOnce() throws {
        let home = PersonalHome(feed: try feed(stations, artists))
        guard case .mixes(let seeds) = home.shelves.first?.content,
              case .artists(let top) = home.shelves.last?.content else { Issue.record("kinds"); return }
        #expect(seeds.map(\.name) == ["Band"])
        #expect(top.map(\.name) == ["No Page", "Band", "Trio"])
        #expect(home.seed?.id == Self.artistID, "the first one with a page")
    }

    // MARK: - The artist Home opens up

    private let albums = """
    {"id":"MPREfixturealbum01","title":"Deep","year":"2024","type":"Album"},
    {"id":"MPREfixturealbum01","title":"Deep","year":"2024","type":"Album"},
    {"id":"MPREfixturealbum02","title":" ","year":"2023","type":"Album"}
    """

    @Test func theTopArtistsReleasesAndLikeArtistsFollow() throws {
        let feed = try feed(songs("quick", "quicksong01"), artists)
        let home = PersonalHome(feed: feed, artist: try page(
            channel: Self.fourthID, albums: albums, singles: #"{"id":"MPREfixturealbum03","title":"Deep","type":"Single"}"#,
            related: """
            {"id":"\(Self.artistID)","name":"Band"},{"id":"\(Self.fourthID)","name":"Band - Topic"},
            {"id":"UCfixtureartist000000009","name":"BAND"},{"id":"\(Self.otherID)","name":"Trio"},
            {"id":"\(Self.thirdID)","name":"Choir"},{"id":"\(Self.thirdID)","name":"Choir"},
            {"id":"UCfixtureartist000000008","name":""}
            """))
        #expect(home.shelves.map(\.id) == [.started, .topArtists, .releases, .related])
        guard case .releases(let releases, _) = home.shelves[2].content,
              case .related(let related, _) = home.shelves[3].content else { Issue.record("kinds"); return }
        #expect(releases.map(\.id) == ["MPREfixturealbum01", "MPREfixturealbum03"])
        #expect(releases.map(\.route) == [.album("MPREfixturealbum01"), .album("MPREfixturealbum03")])
        #expect(releases.map(\.subtitle) == ["Album · 2024", "Single"], "a year only when the server has one")
        #expect(related.map(\.title) == ["Choir"], "not the artist, not one already above, each once, none nameless")
        #expect(home.shelves[2].subtitle == "Discover more from" && home.shelves[2].title == "Band")
        #expect(home.shelves[3].subtitle == "More like" && home.shelves[3].title == "Band")
        #expect(home.shelves.filter(HomeFilter.artists.holds).map(\.id) == [.topArtists, .releases, .related])
        #expect(home.shelves.filter(HomeFilter.songs.holds).map(\.id) == [.started], "none of the page's songs or videos")
    }

    @Test func aHiddenEmptyOrOtherArtistAddsNothing() throws {
        let feed = try feed(artists)
        let plain = PersonalHome(feed: feed)
        #expect(PersonalHome(feed: feed, artist: try page(albums: albums, blocked: true)) == plain)
        #expect(PersonalHome(feed: feed, artist: try page()) == plain)
        #expect(PersonalHome(feed: feed, artist: try page(id: Self.thirdID, albums: albums)) == plain, "not the top artist's page")
        #expect(PersonalHome(feed: try self.feed(songs("quick", "quicksong01")), artist: try page(albums: albums)).shelves
            .map(\.id) == [.started], "no top artist (one just hidden): nothing of theirs")
    }

    @Test func noDuplicateArtistOrNonRadioSeedIsPresentedAsAMix() throws {
        let home = PersonalHome(feed: try feed(
            stations.replacingOccurrences(of: "seedsong001", with: "nd:42"),
            artists.replacingOccurrences(of: Self.otherID, with: Self.artistID)))
        #expect(home.artists.map(\.name) == ["No Page", "Band"])
        #expect(home.shelves.map(\.id) == [.topArtists])
    }

    @Test func historyFiltersBeforeBuildingTheQueueAndGrid() async throws {
        let server = FixtureServer()
        let api = ReefAPI(server: TestServers.fixture, transport: FixtureTransport(server: server))
        let model = HomeHistoryModel()
        await model.load(using: api).value
        let history = try #require(model.history(on: api.server).value)
        #expect(server.requests.count == 3)
        #expect(server.requests.allSatisfy { $0.method == "GET" })
        #expect(server.requests.first { $0.path == "/api/listens" }?.query == ["counted": "1", "limit": "50"])
        let feed = try await api.home()
        let recents = history.songs(in: feed) { _ in false }
        #expect(recents.map(\.id) == (1...10).map { String(format: "fixHEARD%03d", $0) })
        let home = PersonalHome(feed: feed, recents: recents)
        #expect(home.shelves.prefix(3).map(\.id) == [.mixes, .recents, .started])
        #expect(ids(home, .recents) == Array(recents.prefix(8)).map(\.id))
        #expect(home.shelves.filter(HomeFilter.mixes.holds).map(\.id) == [.mixes, .feature])
        let lists = (1...9).map { PlaylistSummary(id: "p\($0)", name: "List \($0)", count: 2) }
        let tiles = HomeTile.collect(hasLikes: true, playlists: lists, home: home)
        #expect(tiles.count == 8)
        #expect(tiles.first?.route == .liked)
        #expect(tiles[1].route == .localPlaylist("p1"))
        #expect(tiles.contains { $0.route == .album(Fixtures.albumID) })
        #expect(tiles.contains { $0.route == .artist(Fixtures.artistID) })
        #expect(HomeTile.collect(hasLikes: false, playlists: [], home: PersonalHome(feed: nil)).isEmpty)
    }

    @Test func linkedDislikesAndHiddenCreditsCannotBypassRestrictions() throws {
        let raw = """
        [{"id":"sp:a"},{"id":"blocked0001"},{"id":"sp:b"},{"id":"bad"},{"id":"nd:1","channel":"A. B - Topic"},
         {"id":"nd:2","artists":[{"name":"Alias","id":"\(Self.artistID)"}]},
         {"id":"sp:c","title":"Newest"},{"id":"allowed0001","title":"Older"},{"id":"mc:3"},{"id":"nd:9"}]
        """
        let log = try JSONDecoder().decode(ListeningHistory.Listens.self, from: Data(raw.utf8))
        let history = ListeningHistory(listens: log, hidden: [.init(id: Self.artistID, name: "AB")],
                                       disliked: [.init(id: "sp:a", until: nil), .init(id: "blocked0002", until: 200),
                                                  .init(id: "nd:9", until: 50)])
        let feed = HomeFeed(shelves: [], links: ["sp:a": "blocked0001", "sp:b": "blocked0002", "sp:c": "allowed0001"])
        let songs = history.songs(in: feed, now: Date(timeIntervalSince1970: 100)) { $0.id == "mc:3" }
        #expect(songs.map(\.id) == ["allowed0001", "mc:3", "nd:9"])
        #expect(songs.first?.title == "Newest")
    }

    @Test func aHiddenCreditAlsoRemovesItsOtherListenUnderTheLinkedID() {
        let log = ListeningHistory.Listens(tracks: [
            Track(id: "blocked0001", title: "Duplicate", artist: "Channel"),
            Track(id: "sp:x", title: "Song", artist: "Hidden"),
            Track(id: "nd:1", title: "Another", artist: "Someone")
        ])
        let history = ListeningHistory(listens: log, hidden: [.init(id: nil, name: "Hidden")], disliked: [])
        let feed = HomeFeed(shelves: [], links: ["sp:x": "blocked0001"])
        #expect(history.songs(in: feed) { _ in false }.map(\.id) == ["nd:1"])
    }

    @Test func historyRejectsLateServersAndFailsClosedOnAnUnavailableBlocklist() async throws {
        let model = HomeHistoryModel()
        let first = model.load(using: api())
        try #require(await gated.waitForRequests(3))
        model.load(using: api())
        let current = model.load(using: api(other))
        try #require(await gated.waitForRequests(6))
        for server in ["h.test", "g.test"] {
            #expect(gated.succeed(host: server, path: "/api/listens", body: #"[{"id":"nd:7"}]"#))
            #expect(gated.succeed(host: server, path: "/api/dislikes", body: "[]"))
            #expect(gated.succeed(host: server, path: "/api/blocklist", body: "[]"))
        }
        await current.value
        await first.value
        #expect(gated.requests.count == 6)
        #expect(model.history(on: host) == .loading)
        #expect(model.history(on: other).value?.listens.tracks.first?.id == "nd:7")
        let refresh = model.load(using: api(other))
        try #require(await gated.waitForRequests(3))
        #expect(gated.succeed(host: "h.test", path: "/api/listens", body: #"[{"id":"nd:8"}]"#))
        #expect(gated.succeed(host: "h.test", path: "/api/dislikes", body: "[]"))
        #expect(gated.fail(host: "h.test", path: "/api/blocklist"))
        await refresh.value
        guard case .failed = model.history(on: other) else { Issue.record("Unverified history visible"); return }
    }

    // MARK: - Asking for that artist

    private let gated = GatedTransport()
    private let host = ServerAddress("https://g.test")!
    private let other = ServerAddress("https://h.test")!

    private func api(_ server: ServerAddress? = nil) -> ReefAPI { ReefAPI(server: server ?? host, transport: gated) }

    private func artist(_ name: String, _ id: String?) throws -> TopArtist {
        let json = #"{"name":"\#(name)","id":\#(id.map { "\"\($0)\"" } ?? "null"),"count":1}"#
        return try JSONDecoder().decode(TopArtist.self, from: Data(json.utf8))
    }

    private func body(_ id: String, _ name: String) -> String { #"{"id":"\#(id)","name":"\#(name)"}"# }

    private func settled(_ task: Task<Void, Never>?) async { await task?.value }

    @Test func theArtistIsAskedForOnceAndAgainOnlyOnARefresh() async throws {
        let model = HomeArtistModel()
        let band = try artist("Band", Self.artistID)
        let first = model.load(band, using: api())
        #expect(await gated.waitForRequests(1))
        #expect(model.load(band, using: api()) == nil, "already on its way")
        #expect(model.page(of: band, on: host) == nil)
        #expect(gated.succeed(host: "g.test", path: "/api/artist/\(Self.artistID)", body: body(Self.artistID, "Band")))
        await settled(first)
        #expect(model.page(of: band, on: host)?.name == "Band")
        model.retryIfFailed()
        #expect(model.load(band, using: api()) == nil, "scrolling past it again asks nothing")
        #expect(gated.requests.count == 1)

        let again = model.reload(band, using: api())
        #expect(await gated.waitForRequests(1))
        #expect(model.page(of: band, on: host)?.name == "Band", "the page stays until the new one is here")
        #expect(gated.fail(host: "g.test", path: "/api/artist/\(Self.artistID)"))
        await settled(again)
        #expect(model.page(of: band, on: host)?.name == "Band")
    }

    @Test func aFailedArtistIsTriedAgainOnTheNextVisitOnly() async throws {
        let model = HomeArtistModel()
        let band = try artist("Band", Self.artistID)
        let first = model.load(band, using: api())
        #expect(await gated.waitForRequests(1))
        #expect(gated.fail(host: "g.test", path: "/api/artist/\(Self.artistID)"))
        await settled(first)
        #expect(model.page(of: band, on: host) == nil)
        #expect(model.load(band, using: api()) == nil)
        model.retryIfFailed()
        let second = model.load(band, using: api())
        #expect(await gated.waitForRequests(1))
        #expect(gated.succeed(host: "g.test", path: "/api/artist/\(Self.artistID)", body: body(Self.artistID, "Band")))
        await settled(second)
        #expect(model.page(of: band, on: host) != nil)
        #expect(gated.requests.count == 2)
    }

    @Test func losingTheSeedInvalidatesItsOutstandingPageEvenIfItReturns() async throws {
        let model = HomeArtistModel()
        let band = try artist("Band", Self.artistID)
        let first = model.load(band, using: api())
        try #require(await gated.waitForRequests(1))
        #expect(model.load(nil, using: api()) == nil)
        #expect(gated.succeed(host: "g.test", path: "/api/artist/\(Self.artistID)", body: body(Self.artistID, "Old")))
        await settled(first)
        #expect(model.page(of: band, on: host) == nil)
        let next = try #require(model.load(band, using: api()))
        try #require(await gated.waitForRequests(1))
        #expect(gated.succeed(host: "g.test", path: "/api/artist/\(Self.artistID)", body: body(Self.artistID, "New")))
        await next.value
        #expect(model.page(of: band, on: host)?.name == "New")
    }

    @Test func aLateArtistNeverShowsForAnotherOneOrAnotherServer() async throws {
        let model = HomeArtistModel()
        let band = try artist("Band", Self.artistID), trio = try artist("Trio", Self.otherID)
        #expect(model.load(try artist("No Page", nil), using: api()) == nil)
        #expect(model.load(nil, using: api()) == nil)
        let late = model.load(band, using: api())
        #expect(await gated.waitForRequests(1))
        let current = model.load(trio, using: api())
        #expect(await gated.waitForRequests(2))
        #expect(gated.succeed(host: "g.test", path: "/api/artist/\(Self.otherID)", body: body(Self.otherID, "Trio")))
        await settled(current)
        #expect(gated.succeed(host: "g.test", path: "/api/artist/\(Self.artistID)", body: body(Self.artistID, "Band")))
        await settled(late)
        #expect(model.page(of: trio, on: host)?.name == "Trio")
        #expect(model.page(of: band, on: host) == nil)

        // The same artist on another server is another question, and the first server's answer never counts there.
        let old = model.reload(trio, using: api())
        #expect(await gated.waitForRequests(1))
        let new = model.load(trio, using: api(other))
        #expect(await gated.waitForRequests(2))
        #expect(model.page(of: trio, on: other) == nil)
        #expect(gated.succeed(host: "h.test", path: "/api/artist/\(Self.otherID)", body: body(Self.otherID, "Trio H")))
        await settled(new)
        #expect(gated.succeed(host: "g.test", path: "/api/artist/\(Self.otherID)", body: body(Self.otherID, "Trio G")))
        await settled(old)
        #expect(model.page(of: trio, on: other)?.name == "Trio H")
        #expect(model.page(of: trio, on: host) == nil)
    }
}
