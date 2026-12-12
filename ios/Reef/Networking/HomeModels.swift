import Foundation

/// `GET /api/home` (`home._present`): Reef's shelves, YouTube Music's own (`ytm:…`) and the mood tiles.
struct HomeFeed: Decodable, Equatable, Sendable {
    let shelves: [HomeShelf]
    /// The first build hasn't finished: only the shelves that need no network are here yet.
    let stale: Bool

    private enum CodingKeys: String, CodingKey {
        case shelves, stale
    }

    init(shelves: [HomeShelf], stale: Bool = false) {
        self.shelves = shelves
        self.stale = stale
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shelves = try container.decode([HomeShelf].self, forKey: .shelves).filter { $0.content != .unsupported }
        stale = try container.decodeIfPresent(Bool.self, forKey: .stale) ?? false
    }
}

struct HomeShelf: Decodable, Equatable, Identifiable, Sendable {
    enum Content: Equatable, Sendable {
        case tracks([Track])
        case cards([BrowseCard])
        case artists([TopArtist])
        case seeds([MixSeed])
        case moods([MoodTile])
        /// A shelf kind added after this app; the feed leaves it out.
        case unsupported
    }

    let id: String
    let title: String
    let content: Content
    /// `ytmusic` for YouTube Music's own shelves.
    let source: String?
    /// The Charts shelf's full playlist.
    let playlistID: String?

    init(id: String, title: String, content: Content, source: String? = nil, playlistID: String? = nil) {
        self.id = id
        self.title = title
        self.content = content
        self.source = source
        self.playlistID = playlistID
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, kind, items, source
        case playlistID = "playlist_id"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        source = try container.decodeIfPresent(String.self, forKey: .source)
        playlistID = try container.decodeIfPresent(String.self, forKey: .playlistID).flatMap(BrowseID.playlist)
        switch try container.decode(String.self, forKey: .kind) {
        case "tracks": content = .tracks(try container.decode([Track].self, forKey: .items))
        case "cards": content = .cards(try BrowseCard.list(from: container, forKey: .items))
        case "artists": content = .artists(try container.decode([TopArtist].self, forKey: .items))
        case "seeds": content = .seeds(try container.decode([MixSeed].self, forKey: .items))
        case "moods": content = .moods(try container.decode([MoodTile].self, forKey: .items))
        default: content = .unsupported
        }
    }
}

/// "Your top artists" (`recommend.top_artists`): the page when the id is known, else a search for the name.
struct TopArtist: Decodable, Hashable, Sendable {
    let name: String
    let id: String?
    let count: Int
    /// The artist's most played track, for the card's art.
    let coverTrackID: String?

    private enum CodingKeys: String, CodingKey {
        case name, id, count
        case coverTrackID = "cover_id"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        id = try container.decodeIfPresent(String.self, forKey: .id).flatMap(BrowseID.artist)
        count = try container.decodeIfPresent(Int.self, forKey: .count) ?? 0
        coverTrackID = try container.decodeIfPresent(String.self, forKey: .coverTrackID).flatMap(TrackID.canonical)
    }
}

/// "Mixed for you" (`recommend.mixes`): radio from a seed track (`/api/radio/<seed id>`).
struct MixSeed: Decodable, Hashable, Sendable {
    let name: String
    let seed: Track
    let with: [String]

    private enum CodingKeys: String, CodingKey {
        case name, seed, with
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        seed = try container.decode(Track.self, forKey: .seed)
        with = try container.decodeIfPresent([String].self, forKey: .with) ?? []
    }

    /// Only a YouTube seed has a radio (`/api/radio` answers 404 for others).
    var hasRadio: Bool { seed.sourceKey == "yt" }
}

/// A mood or genre tile (`tiles.load`): its page when `params` is set, else a search for `query`.
struct MoodTile: Decodable, Hashable, Sendable {
    let label: String
    let query: String
    let params: String?
    let art: URL?

    private enum CodingKeys: String, CodingKey {
        case label, query, params, art
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decode(String.self, forKey: .label)
        query = try container.decodeIfPresent(String.self, forKey: .query) ?? label
        params = try container.decodeIfPresent(String.self, forKey: .params).flatMap(BrowseID.moodParams)
        art = try container.decodeArtwork(forKey: .art)
    }

    var route: BrowseRoute {
        params.map { .mood(params: $0, title: label) } ?? .search(query)
    }
}
