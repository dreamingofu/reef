import Foundation

/// Spotify's art for one song, album or artist, as `GET /api/artwork/spotify` answers it: exactly
/// `{provider: "spotify", kind, id, title, artist, image_url, spotify_url}`.
///
/// Strict: the image must be `https://i.scdn.co/image/<40 lowercase hex>` (no query, fragment, port or credentials)
/// and the link exactly `https://open.spotify.com/<kind>/<id>` for the same kind and id. Anything else fails to
/// decode and the app keeps the cover it has.
struct SpotifyArtworkMatch: Decodable, Hashable, Sendable {
    let kind: ArtworkIdentity.Kind
    /// The 22-character Spotify id of the matched song, album or artist.
    let id: String
    /// What Spotify calls it (for the link's spoken label).
    let title: String
    let artist: String
    let imageURL: URL
    /// The matched entity on Spotify; it says where the art is from, never where audio comes from.
    let spotifyURL: URL

    private enum CodingKeys: String, CodingKey {
        case provider, kind, id, title, artist
        case imageURL = "image_url"
        case spotifyURL = "spotify_url"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(String.self, forKey: .provider) == "spotify" else {
            throw DecodingError.dataCorruptedError(forKey: .provider, in: container, debugDescription: "Not Spotify")
        }
        guard let kind = ArtworkIdentity.Kind(rawValue: try container.decode(String.self, forKey: .kind)) else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown kind")
        }
        guard let id = ArtworkIdentity.spotifyID(try container.decode(String.self, forKey: .id)) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "Not a Spotify id")
        }
        guard let image = Self.imageURL(try container.decode(String.self, forKey: .imageURL)) else {
            throw DecodingError.dataCorruptedError(forKey: .imageURL, in: container, debugDescription: "Not a Spotify image")
        }
        let link = try container.decode(String.self, forKey: .spotifyURL)
        guard let spotifyURL = URL(string: "https://open.spotify.com/\(kind.rawValue)/\(id)"),
              link == spotifyURL.absoluteString
        else {
            throw DecodingError.dataCorruptedError(forKey: .spotifyURL, in: container,
                                                   debugDescription: "Not this entity's Spotify link")
        }
        self.kind = kind
        self.id = id
        title = try container.decode(String.self, forKey: .title)
        artist = try container.decode(String.self, forKey: .artist)
        imageURL = image
        self.spotifyURL = spotifyURL
    }

    /// A match kept from an earlier answer, under the same rules; nil when it breaks one.
    init?(kind: ArtworkIdentity.Kind, id: String, title: String, artist: String, image: String) {
        guard let id = ArtworkIdentity.spotifyID(id), let imageURL = Self.imageURL(image),
              let spotifyURL = URL(string: "https://open.spotify.com/\(kind.rawValue)/\(id)")
        else { return nil }
        self.kind = kind
        self.id = id
        self.title = title
        self.artist = artist
        self.imageURL = imageURL
        self.spotifyURL = spotifyURL
    }

    /// `https://i.scdn.co/image/<40 lowercase hex>` exactly, else nil.
    static func imageURL(_ text: String) -> URL? {
        guard text.wholeMatch(of: #/https:\/\/i\.scdn\.co\/image\/[0-9a-f]{40}/#) != nil,
              let url = URL(string: text),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host == "i.scdn.co", components.port == nil,
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil
        else { return nil }
        return url
    }
}

/// How `GET /api/artwork/spotify` answered.
enum SpotifyArtworkAnswer: Equatable, Sendable {
    /// 200 with a valid match of the asked kind (and id, when one was sent).
    case match(SpotifyArtworkMatch)
    /// 404 `no_match` (no confident match), 400 `invalid_request`, or a 200 that isn't a valid match of what was
    /// asked: this identity keeps its own cover.
    case noMatch
    /// A 404 that isn't the route's own (a server from before the route): no lookups on this server for a while.
    case unsupported
    /// 503 `spotify_off`: Spotify is switched off on the server. Spotify art already shown must go.
    case off
    /// 503 `busy`: too many lookups at once; try again after `retryAfter` seconds. Nothing already found changes.
    case busy(retryAfter: Int)
    /// 503 `spotify_unavailable` (or any other server trouble): Spotify can't be asked right now.
    case unavailable
}
