import Foundation
import Testing
@testable import Reef

/// Which existing route each call uses, with what method, query and body, and how errors come back.
struct ReefAPIRouteTests {
    private let server = ServerAddress("http://100.78.71.110:5274")!

    private func api(_ transport: some HTTPTransport) -> ReefAPI {
        ReefAPI(server: server, transport: transport)
    }

    private static let track = Track(id: "mc:42", title: "Lossless", artist: "Trio", album: "Deep", duration: 240,
                                     liked: false, kept: false)

    @Test func searchRoutesFollowTheSourceAndFilter() async throws {
        let transport = FakeTransport()
        transport.responses["/api/search"] = (200, "[]")
        transport.responses["/api/search/all"] = (200, #"{"top":null,"songs":[],"videos":[],"albums":[],"artists":[],"playlists":[]}"#)
        transport.responses["/api/link"] = (200, #"{"kind":"track","title":null,"tracks":[]}"#)
        let api = api(transport)
        _ = try await api.search("a", source: "mc")
        _ = try await api.searchAll("b")
        _ = try await api.searchVideos("c")
        _ = try await api.searchCards("d", filter: .albums)
        _ = try await api.link("https://youtu.be/NOMa56y_Was")
        let urls = transport.requests.map { $0.url!.path() + "?" + ($0.url!.query(percentEncoded: true) ?? "") }
        #expect(urls == ["/api/search?q=a&src=mc", "/api/search/all?q=b", "/api/search?filter=videos&q=c",
                         "/api/search?filter=albums&q=d", "/api/link?url=https%3A%2F%2Fyoutu.be%2FNOMa56y_Was"])
        #expect(transport.requests.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil })
    }

    @Test func browseAndArtRoutes() async throws {
        let transport = FakeTransport()
        let api = api(transport)
        #expect(api.artworkURL(for: "nd:al-1", size: 160)?.absoluteString
                == "http://100.78.71.110:5274/api/art/nd%3Aal-1?size=160")
        #expect(api.artworkURL(for: "pq:0123abcd", size: 160) == nil)
        #expect(api.coverURL(for: "al-1", size: 320).absoluteString == "http://100.78.71.110:5274/api/cover/al-1?size=320")
        transport.responses["/api/mood"] = (200, #"{"title":"x","playlists":[]}"#)
        _ = try await api.mood("ggMPOg1uX1JOQWZFeDByc2Jm")
        #expect(transport.requests.last?.url?.query() == "params=ggMPOg1uX1JOQWZFeDByc2Jm")
    }

    @Test func writesSendTheServersBodies() async throws {
        let server = FixtureServer()
        let api = api(FixtureTransport(server: server))
        _ = try await api.like(Self.track)
        try await api.unlike(Self.track.id)
        let created = try await api.createPlaylist(named: "Gym")
        _ = try await api.renamePlaylist(created.id, to: "Gym 2")
        _ = try await api.addTracks([Self.track, Fixtures.searchSongs[0]], to: created.id)
        _ = try await api.moveTrack(from: 1, to: 0, in: created.id)
        _ = try await api.removeTrack(at: 0, expectedID: Fixtures.searchSongs[0].id, from: created.id)
        try await api.deletePlaylist(created.id)

        let writes = server.writes
        #expect(writes.map { "\($0.method) \($0.path)" } == [
            "PUT /api/likes/mc:42", "DELETE /api/likes/mc:42", "POST /api/playlists",
            "PATCH /api/playlists/\(created.id)", "POST /api/playlists/\(created.id)/tracks",
            "POST /api/playlists/\(created.id)/move", "DELETE /api/playlists/\(created.id)/tracks/0",
            "DELETE /api/playlists/\(created.id)",
        ])
        let like = try #require(writes[0].json)
        #expect(like["id"] as? String == "mc:42" && like["channel"] as? String == "Trio")
        #expect(like["liked"] == nil && like["kept"] == nil)
        #expect(writes[1].body == nil)
        #expect(writes[2].json?["name"] as? String == "Gym")
        #expect(writes[3].json?.keys.sorted() == ["name"])
        let added = try #require(writes[4].json?["tracks"] as? [[String: Any]])
        #expect(added.map { $0["id"] as? String } == ["mc:42", "fixAAAAAAA1"])
        #expect(writes[5].json?["from"] as? Int == 1 && writes[5].json?["to"] as? Int == 0)
        #expect(writes[6].query == ["id": "fixAAAAAAA1"])
        #expect(server.playlists.allSatisfy { $0.id != created.id })
    }

    @Test func keepOutcomesFollowTheServersAnswer() async throws {
        let server = FixtureServer()
        let api = api(FixtureTransport(server: server))
        guard case .queued(let job) = try await api.keep(Self.track) else { Issue.record("not queued"); return }
        #expect(job.trackID == "mc:42" && job.status == .queued)
        let keep = try #require(server.writes.last?.json)
        #expect(keep["id"] as? String == "mc:42" && keep["title"] as? String == "Lossless")
        #expect(keep["channel"] as? String == "Trio" && keep["duration"] as? Double == 240)

        #expect(try await api.keep(Self.track) == .alreadyKeeping(job))
        _ = try await api.jobs()
        _ = try await api.jobs()
        #expect(try await api.keep(Self.track) == .alreadyKept)
        await #expect(throws: ReefAPIError.server(status: 400, message: "Library tracks are already in your library",
                                                  hint: nil)) {
            try await api.keep(Track(id: "nd:1", title: "x", artist: "y"))
        }
    }

    @Test func errorsCarryTheServersMessage() async {
        let transport = FakeTransport()
        let api = api(transport)
        transport.responses["/api/album/MPREb_abcdefgh"] =
            (502, #"{"error":"YouTube Music is off (REEF_YTMUSIC=0)","block":"UNKNOWN","hint":null}"#)
        await #expect(throws: ReefAPIError.server(status: 502, message: "YouTube Music is off (REEF_YTMUSIC=0)",
                                                  hint: nil)) {
            try await api.album("MPREb_abcdefgh")
        }
        transport.responses["/api/home"] = (403, "Reef is only open on Tailscale.")
        do {
            _ = try await api.home()
            Issue.record("no error")
        } catch {
            #expect(error as? ReefAPIError == .httpStatus(403))
            #expect(ReefAPIError.message(for: error).contains("Tailscale"))
        }
        transport.responses["/api/home"] = (200, "<html>")
        await #expect {
            try await api.home()
        } throws: { error in
            guard case ReefAPIError.decoding = error else { return false }
            return true
        }
    }

    @Test func errorMessagesSayWhatToDo() {
        #expect(ReefAPIError.message(for: ReefAPIError.httpStatus(401)).contains("password"))
        #expect(ReefAPIError.message(for: URLError(.cannotConnectToHost)).contains("Tailscale"))
        #expect(ReefAPIError.message(for: URLError(.notConnectedToInternet)).contains("offline"))
        #expect(ReefAPIError.message(for: ReefAPIError.server(status: 502, message: "Bot check", hint: "Use mobile data."))
                == "Bot check Use mobile data.")
        #expect(ReefAPIError.isAmbiguous(URLError(.networkConnectionLost)))
        #expect(ReefAPIError.isAmbiguous(ReefAPIError.httpStatus(502)))
        #expect(ReefAPIError.isAmbiguous(ReefAPIError.decoding("x")))
        #expect(!ReefAPIError.isAmbiguous(ReefAPIError.httpStatus(409)))
    }
}
