import Foundation

/// One of the server's sources (`GET /api/sources`, `sources.enabled`).
struct SourceInfo: Decodable, Hashable, Identifiable, Sendable {
    /// How a source's songs play: its own audio, or a matched recording on another source (a catalog source).
    enum Playback: String, Decodable, Sendable {
        case direct, matched
    }

    let key: String
    let name: String
    /// Whether a track from here can be kept (saved on the server); library tracks already are.
    let canKeep: Bool
    /// The server's default source (Settings › Default source).
    let isDefault: Bool
    /// A catalog source (`catalog_only`): song metadata only; its songs play as a matched YouTube
    /// recording, never the service's own audio.
    let catalogOnly: Bool
    /// Whether the source plays only once its service is connected (Settings › Services); nil when the server
    /// doesn't say (older servers).
    let requiresConnection: Bool?

    var id: String { key }
    var playback: Playback { catalogOnly ? .matched : .direct }

    /// The catalog sources this app knows (Spotify and Apple Music; Bugs, Melon and Genie are retired), by key: how their songs are labeled even before,
    /// or without, the server's list (a cold restore, another server, an older server that doesn't say).
    static let catalogNames: [String: String] = [
        "sp": "Spotify", "ap": "Apple Music", "bg": "Bugs", "ml": "Melon", "gn": "Genie",
    ]

    init(key: String, name: String, canKeep: Bool, isDefault: Bool, catalogOnly: Bool? = nil,
         requiresConnection: Bool? = nil) {
        self.key = key
        self.name = name
        self.canKeep = canKeep
        self.isDefault = isDefault
        self.catalogOnly = catalogOnly ?? (Self.catalogNames[key] != nil)
        self.requiresConnection = requiresConnection
    }

    private enum CodingKeys: String, CodingKey {
        case key, name, playback
        case canKeep = "can_keep"
        case isDefault = "default"
        case catalogOnly = "catalog_only"
        case requiresConnection = "requires_connection"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        guard TrackID.sourceKeys.contains(key) else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: container, debugDescription: "Unknown source")
        }
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? key
        canKeep = try container.decodeIfPresent(Bool.self, forKey: .canKeep) ?? false
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        // Both optional (older servers send neither); when sent they must agree with each other, and a source this
        // app knows as a catalog can't claim its own audio.
        let known = Self.catalogNames[key] != nil
        let catalogOnly = try container.decodeIfPresent(Bool.self, forKey: .catalogOnly)
        let playback = try container.decodeIfPresent(Playback.self, forKey: .playback)
        let resolved = catalogOnly ?? playback.map { $0 == .matched } ?? known
        if let playback, (playback == .matched) != resolved {
            throw DecodingError.dataCorruptedError(forKey: .playback, in: container,
                                                   debugDescription: "playback contradicts catalog_only")
        }
        if known, !resolved {
            throw DecodingError.dataCorruptedError(forKey: .catalogOnly, in: container,
                                                   debugDescription: "A catalog source plays a matched recording")
        }
        self.catalogOnly = resolved
        requiresConnection = try container.decodeIfPresent(Bool.self, forKey: .requiresConnection)
    }
}

/// One row of `GET /api/sources`: a source this app knows (decoded strictly), or one a newer server added, which
/// is left out of the list instead of failing it. A row whose key isn't two lowercase letters still fails.
enum SourceRow: Decodable, Sendable {
    case known(SourceInfo)
    case unknown(key: String)

    private enum CodingKeys: String, CodingKey {
        case key
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let key = try container.decode(String.self, forKey: .key)
        if TrackID.sourceKeys.contains(key) {
            self = .known(try SourceInfo(from: decoder))
        } else if key.count == 2, key.allSatisfy({ $0.isASCII && $0.isLowercase }) {
            self = .unknown(key: key)
        } else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: container, debugDescription: "Not a source key")
        }
    }

    var known: SourceInfo? {
        if case .known(let source) = self { source } else { nil }
    }
}

/// YouTube result kinds (`ytmusic.SEARCH_KINDS`): `all` is `/api/search/all`, the others `/api/search?filter=`.
enum SearchFilter: String, CaseIterable, Hashable, Sendable {
    case all, songs, videos, albums, artists, playlists

    var title: String {
        switch self {
        case .all: "All"
        case .songs: "Songs"
        case .videos: "Videos"
        case .albums: "Albums"
        case .artists: "Artists"
        case .playlists: "Playlists"
        }
    }
}

/// `GET /api/search/all`: one YouTube Music search grouped by kind.
struct SearchAllResults: Decodable, Equatable, Sendable {
    let top: BrowseCard?
    let songs: [Track]
    let videos: [Track]
    let albums: [BrowseCard]
    let artists: [BrowseCard]
    let playlists: [BrowseCard]
    /// YouTube Music was off or failed: only songs, from the plain YouTube search.
    let fallback: Bool

    private enum CodingKeys: String, CodingKey {
        case top, songs, videos, albums, artists, playlists, fallback
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.top), try !container.decodeNil(forKey: .top) {
            do {
                top = try container.decode(BrowseCard.self, forKey: .top)
            } catch is BrowseCard.UnknownType {
                top = nil
            }
        } else {
            top = nil
        }
        // The server always sends every group (empty when it has nothing, songs only on the fallback), so a
        // missing, null or mistyped group is not a search result.
        songs = try container.decode([Track].self, forKey: .songs)
        videos = try container.decode([Track].self, forKey: .videos)
        albums = try container.decode([BrowseCard.KnownCard].self, forKey: .albums).compactMap(\.card)
        artists = try container.decode([BrowseCard.KnownCard].self, forKey: .artists).compactMap(\.card)
        playlists = try container.decode([BrowseCard.KnownCard].self, forKey: .playlists).compactMap(\.card)
        fallback = try container.decodeIfPresent(Bool.self, forKey: .fallback) ?? false
    }

    var isEmpty: Bool {
        top == nil && songs.isEmpty && videos.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty
    }
}

/// `GET /api/link?url=`: the tracks behind a pasted YouTube / YouTube Music link.
struct LinkResult: Decodable, Equatable, Sendable {
    enum Kind: String, Decodable, Sendable {
        case track, playlist
    }

    let kind: Kind
    let title: String?
    let tracks: [Track]

    /// Whether `text` is a link `/api/link` reads (`app.parse_link`: YouTube and YouTube Music hosts).
    static func isSupportedLink(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(" ") else { return false }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: withScheme), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host()?.lowercased()
        else { return false }
        return supportedHosts.contains(host)
    }

    static let supportedHosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be", "www.youtu.be",
    ]
}
