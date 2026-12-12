#if DEBUG
import UIKit

/// Spotify artwork for UI tests, opt-in with `-ReefUITestSpotifyArtwork`: `/api/artwork/spotify` answers for a few
/// fixture songs, the album and the artist, and `i.scdn.co` serves images in colours no other fixture cover has, so
/// a test can tell Spotify art from the server's cover by its pixels. Everything else goes to the fixture server.
///
/// - "Fixture Tide" (song), "Fixture Deep" (album), "Fixture Band" (artist) and the Spotify song
///   `sp:4PTG3Z6ehGkBFwjybzWkR8` match.
/// - The long "Fixture Undertow…" song matches, but its image doesn't decode: the server's cover stays.
/// - Anything else is the route's own 404 (`no_match`).
struct SpotifyArtworkFixtureTransport: HTTPTransport {
    let base: FixtureTransport

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw ReefAPIError.notHTTP }
        if url.host() == SpotifyArtworkFixtures.imageHost {
            let hash = url.lastPathComponent
            if let color = SpotifyArtworkFixtures.colors[hash] {
                return try Self.answer(url, 200, SpotifyArtworkFixtures.png(color), type: "image/png")
            }
            if hash == SpotifyArtworkFixtures.brokenHash {
                return try Self.answer(url, 200, Data("not an image".utf8), type: "image/png")
            }
            return try Self.answer(url, 404, Data(), type: "text/plain")
        }
        if url.path(percentEncoded: false).hasSuffix("/api/artwork/spotify") {
            let query = Dictionary(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .map { ($0.name, $0.value ?? "") } ?? [], uniquingKeysWith: { _, last in last })
            if let body = SpotifyArtworkFixtures.match(for: query) {
                return try Self.answer(url, 200, JSONSerialization.data(withJSONObject: body), type: "application/json")
            }
            let miss = ["error": "no_match", "message": "Spotify has no confident match"]
            return try Self.answer(url, 404, JSONSerialization.data(withJSONObject: miss), type: "application/json")
        }
        return try await base.data(for: request)
    }

    private static func answer(_ url: URL, _ status: Int, _ body: Data, type: String) throws -> (Data, HTTPURLResponse) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": type, "Cache-Control": "no-store"])
        else { throw URLError(.badServerResponse) }
        return (body, response)
    }
}

enum SpotifyArtworkFixtures {
    static let imageHost = "i.scdn.co"

    struct Entity {
        let kind: String
        let id: String
        let title: String
        let artist: String
        let hash: String
    }

    static let track = Entity(kind: "track", id: "1FixtureTideSpotify001", title: "Fixture Tide",
                              artist: "Fixture Band", hash: String(repeating: "a1", count: 20))
    static let album = Entity(kind: "album", id: "2FixtureDeepSpotify002", title: "Fixture Deep",
                              artist: "Fixture Band", hash: String(repeating: "b2", count: 20))
    static let artist = Entity(kind: "artist", id: "3FixtureBandSpotify003", title: "Fixture Band",
                               artist: "Fixture Band", hash: String(repeating: "c3", count: 20))
    static let spotifySong = Entity(kind: "track", id: "4PTG3Z6ehGkBFwjybzWkR8", title: "Fixture Spotify Song",
                                    artist: "Fixture Band", hash: String(repeating: "d4", count: 20))
    static let brokenHash = String(repeating: "e5", count: 20)
    static let broken = Entity(kind: "track", id: "5FixtureUndertowSpot05",
                               title: "Fixture Undertow (An Extremely Long Extended Version Title That Has To Wrap On Small Phones)",
                               artist: "Fixture Band featuring A Very Long List Of Guest Artists", hash: brokenHash)

    /// Opaque colours far from the fixture cover's (a translucent green), one per kind, so screenshots tell them
    /// apart: crimson songs, blue albums, orange artists, purple for the Spotify song.
    static let colors: [String: UIColor] = [
        track.hash: UIColor(red: 0.86, green: 0.08, blue: 0.24, alpha: 1),
        album.hash: UIColor(red: 0, green: 0.3, blue: 1, alpha: 1),
        artist.hash: UIColor(red: 1, green: 0.55, blue: 0, alpha: 1),
        spotifySong.hash: UIColor(red: 0.6, green: 0, blue: 0.9, alpha: 1),
    ]

    private static let entities = [track, album, artist, spotifySong, broken]

    /// The answer for a query, matched on kind, title and artist exactly (and the id, when one is sent).
    static func match(for query: [String: String]) -> [String: Any]? {
        guard let entity = entities.first(where: { entity in
            entity.kind == query["kind"] && entity.title == query["title"]
                && (entity.kind == "artist" || entity.artist == query["artist"])
                && (query["id"] == nil || query["id"] == entity.id)
        }) else { return nil }
        return ["provider": "spotify", "kind": entity.kind, "id": entity.id, "title": entity.title,
                "artist": entity.artist, "image_url": "https://\(imageHost)/image/\(entity.hash)",
                "spotify_url": "https://open.spotify.com/\(entity.kind)/\(entity.id)"]
    }

    static func png(_ color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 64, height: 64)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
#endif
