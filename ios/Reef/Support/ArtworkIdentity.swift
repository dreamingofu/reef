import Foundation

/// What a cover shows, as metadata: a song, an album or an artist, named the way the server named it. The app asks
/// the server for Spotify's art of exactly this (`GET /api/artwork/spotify`); without a confident match the cover the
/// server already chose stays.
///
/// Built only from fields that mean what they say: a track's title / artist / album / length (and its Spotify id
/// when the track *is* a Spotify track, `sp:<22 base62>`), an album's title and real artist, an artist's name. Never
/// a page id of another service, never a subtitle that may hold something else (a release's type and year). When
/// a field the kind needs is missing there is no identity, and so no lookup.
struct ArtworkIdentity: Hashable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case track
        case album
        case artist
    }

    let kind: Kind
    /// The song, album or artist name.
    let title: String
    /// The credited artist (songs and albums; nil for an artist).
    let artist: String?
    /// A song's album, when known.
    let album: String?
    /// A song's length in whole seconds, when known.
    let duration: Int?
    /// A song's own Spotify id (only for an `sp:` track).
    let spotifyID: String?

    /// Nil when a name the lookup would send is longer than the server takes: a shortened name is another name.
    private init?(kind: Kind, title: String, artist: String?, album: String? = nil, duration: Double? = nil,
                  spotifyID: String? = nil) {
        guard case .valid(let title) = Self.clean(title) else { return nil }
        var artistName: String?
        if kind != .artist {
            guard let artist, case .valid(let name) = Self.clean(artist) else { return nil }
            artistName = name
        }
        var albumName: String?
        if kind == .track, let album {
            switch Self.clean(album) {
            case .valid(let name): albumName = name
            case .empty: albumName = nil
            case .tooLong: return nil
            }
        }
        var seconds: Int?
        if kind == .track, let duration, duration.isFinite, duration > 0 {
            guard let whole = Int(exactly: duration.rounded()), whole <= Self.maxDuration else { return nil }
            seconds = whole
        }
        self.kind = kind
        self.title = title
        self.artist = artistName
        self.album = albumName
        self.duration = seconds
        self.spotifyID = kind == .track ? spotifyID.flatMap(Self.spotifyID) : nil
    }

    /// A song. Placeholders (`pq:`) count too: their title and artist are the song the import named.
    static func track(_ track: Track) -> ArtworkIdentity? {
        let native = track.sourceKey == "sp" ? String(track.id.dropFirst(3)) : nil
        return ArtworkIdentity(kind: .track, title: track.title, artist: track.artist, album: track.album,
                               duration: track.duration, spotifyID: native)
    }

    /// An album by `artist` (its real artist line, never a type or year).
    static func album(title: String, artist: String?) -> ArtworkIdentity? {
        ArtworkIdentity(kind: .album, title: title, artist: artist)
    }

    /// An artist by name.
    static func artist(_ name: String) -> ArtworkIdentity? {
        ArtworkIdentity(kind: .artist, title: name, artist: nil)
    }

    /// A card's subject. Songs carry their track; artists are named by the title. Albums need an artist: the card's
    /// own credits (search results), else `artist` (an artist page's release), else the subtitle of a home card,
    /// which `ytmusic._card` fills with the artist names or, when there are none, the bare year (never an artist).
    /// Playlists have none.
    static func card(_ card: BrowseCard, artist: String? = nil) -> ArtworkIdentity? {
        switch card.kind {
        case .track(let track):
            return Self.track(track)
        case .artist:
            return Self.artist(card.title)
        case .playlist:
            return nil
        case .album:
            let credited = card.artists.map(\.name).filter { !$0.isEmpty }.joined(separator: ", ")
            if !credited.isEmpty {
                return album(title: card.title, artist: credited)
            }
            if let artist {
                return album(title: card.title, artist: artist)
            }
            guard card.subtitleKind == .artistsOrYear, let subtitle = card.subtitle,
                  subtitle.wholeMatch(of: #/\s*[0-9]{4}\s*/#) == nil
            else { return nil }
            return album(title: card.title, artist: subtitle)
        }
    }

    /// The query `/api/artwork/spotify` takes: `kind`, `title`, and `artist` / `album` / `duration` / `id` when set.
    var query: [String: String] {
        var query = ["kind": kind.rawValue, "title": title]
        query["artist"] = artist
        query["album"] = album
        query["duration"] = duration.map(String.init)
        query["id"] = spotifyID
        return query
    }

    private enum Cleaned {
        case valid(String)
        case empty
        case tooLong
    }

    /// The server's limits (`spotify_artwork_api.TEXT_MAX`, counted in code points like Python, and `DURATION_MAX`).
    private static let maxText = 200
    private static let maxDuration = 86_400

    /// Trimmed and single-spaced like the server does it; never shortened.
    private static func clean(_ text: String) -> Cleaned {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return .empty }
        let joined = words.joined(separator: " ")
        return joined.unicodeScalars.count <= maxText ? .valid(joined) : .tooLong
    }

    /// 22 base62 characters.
    static func spotifyID(_ raw: String) -> String? {
        raw.count == 22 && raw.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? raw : nil
    }
}
