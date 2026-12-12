import Foundation
import Testing
@testable import Reef

/// Catalog sources (Spotify, Apple Music, and the retired Bugs, Melon and Genie an older server may list): how their `/api/sources` rows decode, what "Keep" and
/// the "Matched audio" label say before and after the server's list, and that they search and stream by their own id.
@MainActor
struct CatalogSourceTests {
    private static let catalogKeys = ["sp", "ap", "bg", "ml", "gn"]

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    private func catalog(loading body: String, on server: ServerAddress) async -> SourceCatalog {
        let transport = FakeTransport()
        transport.responses["/api/sources"] = (200, body)
        let catalog = SourceCatalog()
        await catalog.load(using: ReefAPI(server: server, transport: transport))
        return catalog
    }

    @Test func everyDeclaredKeyDecodesAndOnlyTheFiveCatalogsAreMatched() throws {
        let rows = TrackID.sourceKeys.sorted().map { key -> String in
            Self.catalogKeys.contains(key)
                ? #"{"key":"\#(key)","name":"N\#(key)","can_keep":false,"catalog_only":true,"playback":"matched"}"#
                : #"{"key":"\#(key)","name":"N\#(key)","can_keep":true}"#
        }
        let sources = try decode([SourceRow].self, "[" + rows.joined(separator: ",") + "]").compactMap(\.known)
        #expect(sources.count == 14)
        #expect(Set(sources.filter(\.catalogOnly).map(\.key)) == Set(Self.catalogKeys))
        #expect(sources.allSatisfy { $0.playback == ($0.catalogOnly ? .matched : .direct) })
    }

    @Test func rowsWithoutTheNewFieldsKeepTheirMeaning() throws {
        // An older server (or one that leaves the fields out): the five catalog keys are still catalogs.
        let sources = try decode([SourceInfo].self, """
        [{"key":"yt","name":"YouTube","can_keep":true},{"key":"js","name":"JioSaavn","can_keep":true},
         {"key":"sp","name":"Spotify","can_keep":false},{"key":"gn","name":"Genie"}]
        """)
        #expect(sources.map(\.catalogOnly) == [false, false, true, true])
        #expect(SourceInfo(key: "ap", name: "Apple Music", canKeep: false, isDefault: false).catalogOnly)
        #expect(!SourceInfo(key: "mc", name: "Monochrome", canKeep: true, isDefault: false).catalogOnly)
    }

    @Test func malformedOrContradictoryCatalogFieldsFailTheRow() {
        for bad in [
            #"[{"key":"sp","name":"Spotify","catalog_only":"yes"}]"#,
            #"[{"key":"sp","name":"Spotify","catalog_only":1}]"#,
            #"[{"key":"sp","name":"Spotify","playback":"stream"}]"#,
            #"[{"key":"sp","name":"Spotify","playback":true}]"#,
            #"[{"key":"sp","name":"Spotify","catalog_only":true,"playback":"direct"}]"#,
            #"[{"key":"yt","name":"YouTube","catalog_only":false,"playback":"matched"}]"#,
            #"[{"key":"sp","name":"Spotify","catalog_only":false}]"#,   // a known catalog claiming its own audio
            #"[{"key":"bg","name":"Bugs","playback":"direct"}]"#,
        ] {
            #expect(throws: DecodingError.self, "\(bad)") { try decode([SourceRow].self, bad) }
        }
    }

    @Test func keepIsConservativeUntilTheServerSaysAndCatalogsNeverKeep() async {
        let server = ServerAddress("https://a.test")!
        let cold = SourceCatalog()
        for (id, keeps) in [("fixAAAAAAA1", true), ("mc:1", false), ("js:abc", false), ("nd:1", false),
                            ("sp:4PTG3Z6ehGkBFwjybzWkR8", false), ("ap:1", false), ("bg:1", false), ("ml:1", false),
                            ("gn:1", false), ("sc:1", false), ("td:1", false)] {
            #expect(cold.canKeep(Track(id: id, title: "t", artist: "a"), on: server) == keeps, "\(id)")
        }
        #expect(!cold.canKeep(Track(id: "pq:0123abcd", title: "t", artist: "a"), on: server))

        let loaded = await catalog(loading: """
        [{"key":"yt","name":"YouTube","can_keep":true,"default":true},
         {"key":"sp","name":"Spotify","can_keep":false,"catalog_only":true,"playback":"matched"}]
        """, on: server)
        #expect(loaded.canKeep(Track(id: "fixAAAAAAA1", title: "t", artist: "a"), on: server))
        #expect(!loaded.canKeep(Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "t", artist: "a"), on: server))
    }

    @Test func theMatchedLabelIsHonestBeforeDuringAndAfterLoading() async {
        let server = ServerAddress("https://a.test")!
        let other = ServerAddress("https://b.test")!
        let spotify = Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "t", artist: "a")
        let genie = Track(id: "gn:98761234", title: "t", artist: "a")
        let youtube = Track(id: "fixAAAAAAA1", title: "t", artist: "a")
        let library = Track(id: "nd:fixnd1", title: "t", artist: "a")

        let cold = SourceCatalog()  // a cold restore: no list yet
        #expect(cold.matchedAudioSource(spotify, on: server) == "Spotify")
        #expect(cold.matchedAudioSource(genie, on: server) == "Genie")
        #expect(cold.matchedAudioSource(youtube, on: server) == nil)
        #expect(cold.matchedAudioSource(library, on: server) == nil)
        #expect(cold.matchedAudioSource(Track(id: "pq:0123abcd", title: "t", artist: "a"), on: server) == nil)

        let loaded = await catalog(loading: """
        [{"key":"yt","name":"YouTube","can_keep":true,"default":true},
         {"key":"sp","name":"Spotify Web","can_keep":false,"catalog_only":true,"playback":"matched"}]
        """, on: server)
        #expect(loaded.matchedAudioSource(spotify, on: server) == "Spotify Web")  // the server's name for it
        #expect(loaded.matchedAudioSource(genie, on: server) == "Genie")         // off there: still a catalog song
        #expect(loaded.matchedAudioSource(youtube, on: server) == nil)
        #expect(loaded.matchedAudioSource(spotify, on: other) == "Spotify")      // another server's list isn't this
    }

    @Test func catalogSongsStreamByTheirOwnIdWhileTheSourceIsOn() {
        let settings = PlaybackSettings(preferLibrary: true, personalize: false, ytMusic: true)
        let on = StreamPolicy(enabledSources: ["yt", "sp"], settings: settings)
        let off = StreamPolicy(enabledSources: ["yt"], settings: settings)
        let spotify = Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "t", artist: "a")
        #expect(on.streamID(for: spotify, libraryCopyFailed: false) == spotify.id)
        #expect(off.streamID(for: spotify, libraryCopyFailed: false) == nil)
    }

    @Test func onlyTheFourProvidersAreEverOfferedWhateverTheServerLists() async {
        let server = ServerAddress("https://old.test")!
        let rows = TrackID.sourceKeys.sorted().map {
            #"{"key":"\#($0)","name":"N\#($0)","can_keep":true,"default":\#($0 == "mc")}"#
        }
        let older = await catalog(loading: "[" + rows.joined(separator: ",") + "]", on: server)
        #expect(older.sources(on: server).value?.map(\.key).sorted() == ["ap", "sc", "sp", "yt"])
        // Its default is a retired provider: search starts on one that is offered, never there.
        #expect(older.defaultSource(on: server).map { TrackID.providers.contains($0.key) } == true)
        #expect(!older.canKeep(Track(id: "mc:1", title: "t", artist: "a"), on: server))
        #expect(ServerHealth(reef: "ok", sources: ["yt", "mc", "nd", "sp"]).providers == ["yt", "sp"])
        // Settings names them in words even before the source list is in.
        let health = ServerHealth(reef: "ok", sources: ["yt", "mc", "nd", "sc", "td", "sp", "ap"])
        #expect(SourceCatalog().names(of: health.providers, on: server) == "YouTube, SoundCloud, Spotify, Apple Music")
        #expect(TrackID.providers.union(TrackID.retiredNames.keys).union(["nd"]) == TrackID.sourceKeys)
    }

    @Test func theFixtureServerListsOnlyImplementedSourcesAndSearchesCatalogs() async throws {
        let server = FixtureServer()
        let api = ReefAPI(server: TestServers.fixture, transport: FixtureTransport(server: server))
        let sources = try await api.sources()
        #expect(sources.map(\.key) == ["yt", "sc", "sp", "ap"])
        #expect(sources.filter(\.catalogOnly).map(\.key) == ["sp", "ap"])
        #expect(sources.filter(\.catalogOnly).allSatisfy { !$0.canKeep })

        let model = SearchModel()
        let request = SearchRequest(query: "fixture", source: "sp", filter: .songs)
        await model.runSearch(request, using: api)
        guard case .loaded(.tracks(let tracks)) = model.state(for: request, on: TestServers.fixture) else {
            Issue.record("no catalog results")
            return
        }
        #expect(tracks.map(\.id) == ["sp:4PTG3Z6ehGkBFwjybzWkR8", "sp:3n3Ppam7vgaVa1iaRUc9Lp"])
    }
}
