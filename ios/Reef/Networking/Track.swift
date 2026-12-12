import Foundation

/// A track as Reef's JSON lists send it (`/api/search`, `/api/history`, `/api/likes`, home shelves, album / artist /
/// playlist pages, local playlists).
///
/// Decoding is strict about what it reads: an id outside Reef's grammar (`TrackID`) or a field of the wrong type
/// fails the whole response, so a malformed successful answer surfaces as an error instead of an unplayable row.
/// Route metadata the server may send in another shape (an album id that isn't an album page) is dropped instead.
struct Track: Codable, Hashable, Identifiable, Sendable {
    /// Canonical: a bare YouTube video id, `mc:…` / `nd:…`, or an import placeholder `pq:…`.
    let id: String
    let title: String
    /// Reef calls the artist line `channel`, whatever the source.
    let artist: String
    let album: String?
    /// Seconds, when the server knows it.
    let duration: Double?
    /// The album page (`/api/album/<id>`) the track belongs to, when it is one.
    let albumID: String?
    /// Each credited artist; `id` is set when it opens an artist page (`UC…`).
    let artists: [ArtistCredit]
    /// What the server said when it sent the list; `LibraryStore` holds the up-to-date answer.
    let liked: Bool?
    let kept: Bool?
    /// The Navidrome copy of a kept track, when the library has scanned it.
    let libraryID: String?
    let explicit: Bool
    /// A placeholder's match key (`key`, the import's own id for the row), sent to `/api/match` with its name.
    let matchKey: String?

    /// An unmatched import row (`pq:…`, `q: true`): never streamed itself; `/api/match` resolves it before it plays.
    var isPlaceholder: Bool { TrackID.isPlaceholder(id) }

    /// The source key (`yt`, `mc`, `nd`, or `pq` for a placeholder).
    var sourceKey: String { TrackID.sourceKey(id) }

    init(id: String, title: String, artist: String, album: String? = nil, duration: Double? = nil,
         albumID: String? = nil, artists: [ArtistCredit] = [], liked: Bool? = nil, kept: Bool? = nil,
         libraryID: String? = nil, explicit: Bool = false, matchKey: String? = nil) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.albumID = albumID
        self.artists = artists
        self.liked = liked
        self.kept = kept
        self.libraryID = libraryID
        self.explicit = explicit
        self.matchKey = matchKey.flatMap(Self.validMatchKey)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, album, duration, artists, liked, kept, explicit
        case matchKey = "key"
        case artist = "channel"
        case albumID = "album_id"
        case libraryID = "nd_id"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .id)
        if TrackID.isPlaceholder(raw) {
            id = raw
        } else if let canonical = TrackID.canonical(raw) {
            id = canonical
        } else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: container,
                                                   debugDescription: "Not a Reef track id: \(raw.prefix(40))")
        }
        // Optional fields may be missing or null, but never another type.
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        artist = try container.decodeIfPresent(String.self, forKey: .artist) ?? ""
        album = try container.decodeIfPresent(String.self, forKey: .album).flatMap { $0.isEmpty ? nil : $0 }
        let seconds = try container.decodeIfPresent(Double.self, forKey: .duration)
        if let seconds, !(seconds >= 0) {
            throw DecodingError.dataCorruptedError(forKey: .duration, in: container,
                                                   debugDescription: "A duration can't be negative.")
        }
        duration = seconds == 0 ? nil : seconds
        albumID = try container.decodeIfPresent(String.self, forKey: .albumID).flatMap(BrowseID.album)
        artists = try container.decodeIfPresent([ArtistCredit].self, forKey: .artists) ?? []
        liked = try container.decodeIfPresent(Bool.self, forKey: .liked)
        kept = try container.decodeIfPresent(Bool.self, forKey: .kept)
        libraryID = try container.decodeIfPresent(String.self, forKey: .libraryID)
            .flatMap { TrackID.canonical("nd:" + $0) == nil ? nil : $0 }
        explicit = try container.decodeIfPresent(Bool.self, forKey: .explicit) ?? false
        // Only a placeholder has a match key; anything malformed is dropped (`playlists.clean_placeholder`).
        matchKey = TrackID.isPlaceholder(id)
            ? (try? container.decodeIfPresent(String.self, forKey: .matchKey)).flatMap(Self.validMatchKey)
            : nil
    }

    /// `matching.valid_key`: 1-200 printable characters without `/`.
    private static func validMatchKey(_ key: String) -> String? {
        guard (1...200).contains(key.count), !key.contains("/"),
              key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return key
    }

    /// The track as the server stores it (`store.clean_track`): the body of a like, a playlist add or a keep.
    /// Per-listener flags (`liked`, `kept`, `nd_id`) are the server's to say, so they are never sent. This is not a
    /// full round trip: `PlaybackSession` stores tracks in its own shape.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(artist, forKey: .artist)
        try container.encodeIfPresent(album, forKey: .album)
        try container.encodeIfPresent(duration, forKey: .duration)
        try container.encodeIfPresent(albumID, forKey: .albumID)
        if !artists.isEmpty {
            try container.encode(artists, forKey: .artists)
        }
        if explicit {
            try container.encode(true, forKey: .explicit)
        }
    }
}

/// One credited artist of a track or album.
struct ArtistCredit: Codable, Hashable, Sendable {
    let name: String
    /// A `UC…` channel id when the artist has a page; any other id is dropped.
    let id: String?

    init(name: String, id: String? = nil) {
        self.name = name
        self.id = id.flatMap(BrowseID.artist)
    }

    private enum CodingKeys: String, CodingKey {
        case name, id
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try container.decodeIfPresent(String.self, forKey: .name) ?? "",
                  id: try container.decodeIfPresent(String.self, forKey: .id))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(id, forKey: .id)
    }
}
