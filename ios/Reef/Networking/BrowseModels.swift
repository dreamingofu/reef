import Foundation

/// An album, playlist, artist or song tile: search groups, YouTube Music home shelves, mood pages
/// (`ytmusic._card` / `_result_card`). Albums, playlists and artists open their page; a song plays.
struct BrowseCard: Decodable, Hashable, Identifiable, Sendable {
    enum Kind: Hashable, Sendable {
        case album
        case playlist
        case artist
        case track(Track)
    }

    let kind: Kind
    /// The page id (`MPRE…`, a list id, `UC…`) or the track id.
    let id: String
    let title: String
    let subtitle: String?
    /// A remote image (YouTube Music / YouTube); a song's art comes from `/api/art` instead.
    let thumb: URL?
    /// An album's credited artists, when the card lists them (search results, `ytmusic._result_card`).
    let artists: [ArtistCredit]
    /// What an album card's subtitle holds: a home card's (`ytmusic._card`) is its artist names or, without any,
    /// the bare year; any other card's mixes type, artists and year, so it never names the artist by itself.
    let subtitleKind: SubtitleKind

    enum SubtitleKind: Hashable, Sendable {
        case artistsOrYear
        case other
    }

    init(kind: Kind, id: String, title: String, subtitle: String? = nil, thumb: URL? = nil,
         artists: [ArtistCredit] = [], subtitleKind: SubtitleKind = .other) {
        self.kind = kind
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.thumb = thumb
        self.artists = artists
        self.subtitleKind = subtitleKind
    }

    /// Where tapping the card goes; nil for a song (it plays).
    var route: BrowseRoute? {
        switch kind {
        case .album: .album(id)
        case .playlist: .remotePlaylist(id)
        case .artist: .artist(id)
        case .track: nil
        }
    }

    var track: Track? {
        if case .track(let track) = kind { return track }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case type, id, title, subtitle, thumb, track, artists
    }

    /// Thrown for a card type this app doesn't know; lists drop those cards (`BrowseCard.list`).
    struct UnknownType: Error {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle).flatMap { $0.isEmpty ? nil : $0 }
        thumb = try container.decodeArtwork(forKey: .thumb)
        // Only search's album cards list credits; a malformed list is dropped rather than failing the card.
        artists = type == "album" ? (try? container.decodeIfPresent([ArtistCredit].self, forKey: .artists)) ?? [] : []
        subtitleKind = type == "album" && !container.contains(.artists) ? .artistsOrYear : .other
        let validate: (String) -> String?
        switch type {
        case "track":
            let track = try container.decode(Track.self, forKey: .track)
            kind = .track(track)
            id = track.id
            return
        case "album":
            kind = .album
            validate = BrowseID.album
        case "playlist":
            kind = .playlist
            validate = BrowseID.playlist
        case "artist":
            kind = .artist
            validate = BrowseID.artist
        default:
            throw UnknownType()
        }
        let raw = try container.decode(String.self, forKey: .id)
        guard let valid = validate(raw) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: container,
                                                   debugDescription: "Not a \(type) id: \(raw.prefix(40))")
        }
        id = valid
    }

    /// Decodes a card list, leaving out cards of a type added after this app (any other fault still fails).
    static func list<Key: CodingKey>(from container: KeyedDecodingContainer<Key>, forKey key: Key) throws -> [BrowseCard] {
        guard container.contains(key), try !container.decodeNil(forKey: key) else { return [] }
        return try container.decode([KnownCard].self, forKey: key).compactMap(\.card)
    }

    /// One list element: the card, or nil for an unknown type (decoding still moves past it).
    struct KnownCard: Decodable, Sendable {
        let card: BrowseCard?

        init(from decoder: any Decoder) throws {
            do {
                card = try BrowseCard(from: decoder)
            } catch is UnknownType {
                card = nil
            }
        }
    }
}

/// An album page (`GET /api/album/<id>`, `ytmusic.album`).
struct AlbumPage: Decodable, Equatable, Sendable {
    let id: String
    let title: String
    let artist: String
    let artists: [ArtistCredit]
    let year: String?
    let thumb: URL?
    let description: String?
    let tracks: [Track]
    /// The album's artist is hidden (blocked); the page still opens because it was asked for.
    let blocked: Bool

    private enum CodingKeys: String, CodingKey {
        case id, title, artist, artists, year, thumb, description, tracks, blocked
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        artist = try container.decodeIfPresent(String.self, forKey: .artist) ?? ""
        artists = try container.decodeIfPresent([ArtistCredit].self, forKey: .artists) ?? []
        year = try container.decodeIfPresent(String.self, forKey: .year)
        thumb = try container.decodeArtwork(forKey: .thumb)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        tracks = try container.decode([Track].self, forKey: .tracks)
        blocked = try container.decodeIfPresent(Bool.self, forKey: .blocked) ?? false
    }
}

/// An artist page (`GET /api/artist/<id>`, `ytmusic.artist`).
struct ArtistPage: Decodable, Equatable, Sendable {
    struct Release: Decodable, Hashable, Identifiable, Sendable {
        let id: String
        let title: String
        let year: String?
        let thumb: URL?
        /// "Album", "Single" or "EP".
        let type: String?

        private enum CodingKeys: String, CodingKey {
            case id, title, year, thumb, type
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let raw = try container.decode(String.self, forKey: .id)
            guard let valid = BrowseID.album(raw) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "Not an album id")
            }
            id = valid
            title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
            year = try container.decodeIfPresent(String.self, forKey: .year)
            thumb = try container.decodeArtwork(forKey: .thumb)
            type = try container.decodeIfPresent(String.self, forKey: .type)
        }

        var card: BrowseCard {
            BrowseCard(kind: .album, id: id, title: title,
                       subtitle: [type, year].compactMap { $0 }.joined(separator: " · "), thumb: thumb)
        }
    }

    struct Related: Decodable, Hashable, Identifiable, Sendable {
        let id: String
        let name: String
        let thumb: URL?

        private enum CodingKeys: String, CodingKey {
            case id, name, thumb
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let raw = try container.decode(String.self, forKey: .id)
            guard let valid = BrowseID.artist(raw) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "Not an artist id")
            }
            id = valid
            name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
            thumb = try container.decodeArtwork(forKey: .thumb)
        }

        var card: BrowseCard {
            BrowseCard(kind: .artist, id: id, title: name, thumb: thumb)
        }
    }

    /// The id the page was asked for by.
    let id: String
    /// The artist's own channel when the server names it; a "Topic" id asks for the same page.
    let channelID: String?
    let name: String
    let thumb: URL?
    let description: String?
    let songs: [Track]
    /// The artist's full songs list, a playlist page.
    let songsPlaylistID: String?
    let albums: [Release]
    let singles: [Release]
    let videos: [Track]
    let related: [Related]
    let blocked: Bool

    private enum CodingKeys: String, CodingKey {
        case id, name, thumb, description, songs, albums, singles, videos, related, blocked
        case songsPlaylistID = "songs_playlist_id"
        case channelID = "channel_id"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        channelID = try container.decodeIfPresent(String.self, forKey: .channelID).flatMap(BrowseID.artist)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        thumb = try container.decodeArtwork(forKey: .thumb)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        songs = try container.decodeIfPresent([Track].self, forKey: .songs) ?? []
        songsPlaylistID = try container.decodeIfPresent(String.self, forKey: .songsPlaylistID).flatMap(BrowseID.playlist)
        albums = try container.decodeIfPresent([Release].self, forKey: .albums) ?? []
        singles = try container.decodeIfPresent([Release].self, forKey: .singles) ?? []
        videos = try container.decodeIfPresent([Track].self, forKey: .videos) ?? []
        related = try container.decodeIfPresent([Related].self, forKey: .related) ?? []
        blocked = try container.decodeIfPresent(Bool.self, forKey: .blocked) ?? false
    }
}

/// A YouTube Music playlist page (`GET /api/playlist/<id>`, `ytmusic.playlist`). Mixes have no title.
struct RemotePlaylistPage: Decodable, Equatable, Sendable {
    let id: String
    let title: String?
    let author: String?
    let thumb: URL?
    let description: String?
    let tracks: [Track]

    private enum CodingKeys: String, CodingKey {
        case id, title, author, thumb, description, tracks
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        author = try container.decodeIfPresent(String.self, forKey: .author)
        thumb = try container.decodeArtwork(forKey: .thumb)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        tracks = try container.decode([Track].self, forKey: .tracks)
    }
}

/// A mood or genre page (`GET /api/mood?params=`): its playlists.
struct MoodPage: Decodable, Equatable, Sendable {
    let title: String?
    let playlists: [BrowseCard]

    private struct Playlist: Decodable {
        let card: BrowseCard

        private enum CodingKeys: String, CodingKey {
            case id, title, subtitle, thumb
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let raw = try container.decode(String.self, forKey: .id)
            guard let id = BrowseID.playlist(raw) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "Not a playlist id")
            }
            card = BrowseCard(kind: .playlist, id: id,
                              title: try container.decodeIfPresent(String.self, forKey: .title) ?? "",
                              subtitle: try container.decodeIfPresent(String.self, forKey: .subtitle),
                              thumb: try container.decodeArtwork(forKey: .thumb))
        }
    }

    private enum CodingKeys: String, CodingKey {
        case title, playlists
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        playlists = try container.decode([Playlist].self, forKey: .playlists).map(\.card)
    }
}

extension KeyedDecodingContainer {
    /// An image URL: missing / null / not an absolute http(s) URL is nil; another JSON type is malformed.
    func decodeArtwork(forKey key: Key) throws -> URL? {
        guard let text = try decodeIfPresent(String.self, forKey: key),
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host() != nil
        else { return nil }
        return url
    }
}
