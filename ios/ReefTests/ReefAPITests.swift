import Foundation
import Testing
@testable import Reef

struct ReefAPITests {
    private let server = ServerAddress("http://100.78.71.110:5274")!

    @Test func healthDecodesTheEnabledSources() async throws {
        let transport = FakeTransport()
        transport.responses["/api/health"] = (200, #"{"reef":"ok","sources":["yt","mc","nd"],"ytdlp":"x"}"#)
        let health = try await ReefAPI(server: server, transport: transport).health()
        #expect(health == ServerHealth(reef: "ok", sources: ["yt", "mc", "nd"]))
        #expect(transport.requests.first?.url?.absoluteString == "http://100.78.71.110:5274/api/health")
    }

    @Test func sourcesLeaveOutOnlySourcesThisAppDoesNotKnow() async throws {
        let transport = FakeTransport()
        transport.responses["/api/sources"] = (200, """
        [{"key":"yt","name":"YouTube","can_keep":true,"codec_label":"AAC","default":true},
         {"key":"js","name":"JioSaavn","can_keep":true,"codec_label":"AAC","default":false},
         {"key":"xx","name":"Newer","can_keep":true,"codec_label":"","default":false}]
        """)
        let api = ReefAPI(server: server, transport: transport)
        #expect(try await api.sources().map(\.key) == ["yt", "js"])
        transport.responses["/api/sources"] = (200, #"[{"key":"yt","name":"YouTube"},{"key":"js","can_keep":1}]"#)
        await #expect(throws: (any Error).self) { try await api.sources() }
    }

    @Test func searchEscapesTheQueryForFlask() async throws {
        let transport = FakeTransport()
        transport.responses["/api/search"] = (200, "[]")
        _ = try await ReefAPI(server: server, transport: transport).search("c++ & ünïcode=#1")
        let query = transport.requests.first?.url?.query(percentEncoded: true)
        #expect(query == "q=c%2B%2B%20%26%20%C3%BCn%C3%AFcode%3D%231")
    }

    @Test func searchResultsDecodeTolerantly() async throws {
        let transport = FakeTransport()
        transport.responses["/api/search"] = (200, """
        [{"id":"NOMa56y_Was","title":"End of Line","channel":"Daft Punk","duration":157,"album":"TRON",
          "artists":[{"id":"x","name":"Daft Punk"}],"kept":false},
         {"id":"nd:9","title":"Kept","channel":"Me","duration":null},
         {"id":"mc:1"}]
        """)
        let tracks = try await ReefAPI(server: server, transport: transport).search("x")
        #expect(tracks.count == 3)
        #expect(tracks[0] == Track(id: "NOMa56y_Was", title: "End of Line", artist: "Daft Punk", album: "TRON",
                                   duration: 157, artists: [ArtistCredit(name: "Daft Punk")], kept: false))
        #expect(tracks[1].duration == nil)
        #expect(tracks[2].title.isEmpty)
    }

    @Test func aMalformedSuccessfulAnswerIsAnError() async {
        let transport = FakeTransport()
        transport.responses["/api/search"] = (200, #"[{"id":"not a canonical id","title":"x"}]"#)
        await #expect {
            try await ReefAPI(server: server, transport: transport).search("x")
        } throws: { error in
            guard case ReefAPIError.decoding = error else { return false }
            return true
        }
    }

    @Test func libraryRoutes() async throws {
        let transport = FakeTransport()
        transport.responses["/api/history"] = (200, #"[{"id":"oSeP_Fx7Ctw","title":"K","channel":"J","file":"/x.opus"}]"#)
        transport.responses["/api/likes"] = (200, "[]")
        let api = ReefAPI(server: server, transport: transport)
        #expect(try await api.keptTracks().map(\.id) == ["oSeP_Fx7Ctw"])
        #expect(try await api.likedTracks().isEmpty)
    }

    @Test func httpErrorsAreTyped() async {
        let transport = FakeTransport()
        transport.responses["/api/health"] = (401, "Password required")
        await #expect(throws: ReefAPIError.httpStatus(401)) {
            try await ReefAPI(server: server, transport: transport).health()
        }
    }

    @Test func streamURLsEncodeTheIdLikeTheWebApp() {
        let api = ReefAPI(server: server, transport: FakeTransport())
        #expect(api.streamURL(for: "NOMa56y_Was").absoluteString == "http://100.78.71.110:5274/api/stream/NOMa56y_Was")
        #expect(api.streamURL(for: "nd:al-1.b").absoluteString == "http://100.78.71.110:5274/api/stream/nd%3Aal-1.b")
        #expect(api.streamURL(for: "mc:5", fresh: "abc").absoluteString
                == "http://100.78.71.110:5274/api/stream/mc%3A5?fresh=abc")
    }

    @Test func aPathPrefixIsKept() {
        let api = ReefAPI(server: ServerAddress("https://host.ts.net/reef/")!, transport: FakeTransport())
        #expect(api.streamURL(for: "x").absoluteString == "https://host.ts.net/reef/api/stream/x")
    }
}
