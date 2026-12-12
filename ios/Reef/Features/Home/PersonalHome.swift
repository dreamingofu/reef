import Foundation
import Observation

/// What Home shows of the server's feed: the listener's own shelves, named one by one (`home.SHELVES`), in Home's order.
/// Charts, moods and YouTube Music's shelves stay in the feed, for Search, and never come through here, whatever they are
/// called. A song shows on Home once.
struct PersonalHome: Equatable {
    struct Shelf: Identifiable, Equatable {
        enum ID: String {
            case mixes, recents, started, listening, feature, onRepeat, jumpBack, topArtists, releases, related
        }

        enum Content: Equatable {
            case mixes([MixSeed])
            /// Everything heard lately; the shelf shows the first `recentsShown`.
            case recents([Track])
            case covers([Track])
            /// Songs as rows, three to a column.
            case songs([Track])
            /// One mix, large.
            case feature(MixSeed)
            case artists([TopArtist])
            /// The top artist's albums and singles.
            case releases([BrowseCard], by: ArtistPage)
            /// Artists like the top one.
            case related([BrowseCard], to: ArtistPage)
        }

        let id: ID
        let title: String
        var subtitle: String?
        let content: Content

        /// The songs it shows.
        var tracks: [Track]? {
            switch content {
            case .recents(let tracks): Array(tracks.prefix(PersonalHome.recentsShown))
            case .covers(let tracks), .songs(let tracks): tracks
            case .mixes, .feature, .artists, .releases, .related: nil
            }
        }
    }

    static let recentsShown = 8
    /// With this many mixes the last one is the large one instead of one more in the row.
    private static let mixesForAFeature = 3
    /// One column of songs: a session with fewer is filled from the rest of the listening.
    private static let column = 3

    let shelves: [Shelf]
    /// The listener's top artists, and the first of them with a page: the one Home opens up.
    let artists: [TopArtist]
    let seed: TopArtist?
    /// What was played, latest first as far as the server says, for the albums among the shortcuts.
    let played: [Track]

    /// The server's shelves Home takes, by id.
    private enum Source: String {
        case quick, liked, mixed
        case onRepeat = "on_repeat", jumpBack = "jump_back", topArtists = "top_artists"

        /// What a session made of it is based on.
        var basis: String {
            switch self {
            case .liked: "likes"
            case .onRepeat: "replays"
            default: "history"
            }
        }
    }

    /// `recents`: what the listener played, as `ListeningHistory.songs` allows it. `artist`: the page of `seed`, once it
    /// is here.
    init(feed: HomeFeed?, recents: [Track] = [], artist: ArtistPage? = nil) {
        /// Reef's own shelf of that id: one that names a source is a provider's.
        func content(_ source: Source) -> HomeShelf.Content? {
            feed?.shelves.first { shelf in
                guard shelf.id == source.rawValue, shelf.source == nil, shelf.playlistID == nil else { return false }
                switch (source, shelf.content) {
                case (.mixed, .seeds(let seeds)): return !seeds.isEmpty
                case (.topArtists, .artists(let artists)): return !artists.isEmpty
                case (.quick, .tracks(let tracks)), (.liked, .tracks(let tracks)),
                     (.onRepeat, .tracks(let tracks)), (.jumpBack, .tracks(let tracks)): return !tracks.isEmpty
                default: return false
                }
            }?.content
        }
        func tracks(_ source: Source) -> [Track] {
            guard case .tracks(let tracks) = content(source) else { return [] }
            return tracks
        }
        var songs = UniqueSongs()
        var shelves: [Shelf] = []
        func add(_ id: Shelf.ID, _ title: String, subtitle: String? = nil, _ content: Shelf.Content, count: Int) {
            guard count > 0 else { return }
            shelves.append(Shelf(id: id, title: title, subtitle: subtitle, content: content))
        }

        var mixes: [MixSeed] = []
        if case .seeds(let seeds) = content(.mixed) {
            var seen = Set<String>()
            var names = Set<String>()
            mixes = seeds.filter {
                $0.hasRadio && !$0.name.isBlank && seen.insert($0.seed.id).inserted && names.insert($0.name.nameKey).inserted
            }
        }
        let feature = mixes.count >= Self.mixesForAFeature ? mixes.removeLast() : nil
        add(.mixes, "Your top mixes", .mixes(mixes), count: mixes.count)

        var once = UniqueSongs()
        let heard = once.take(recents)
        _ = songs.take(Array(heard.prefix(Self.recentsShown)))
        add(.recents, "Recents", .recents(heard), count: heard.count)

        // The server's picks, else the strongest shelf of what the listener plays.
        for source in [Source.quick, .onRepeat, .jumpBack, .liked] {
            let lead = songs.take(tracks(source))
            guard !lead.isEmpty else { continue }
            add(.started, "To get you started", .covers(lead), count: lead.count)
            break
        }

        var session: [Track] = [], basis: [String] = []
        for source in [Source.liked, .onRepeat, .jumpBack] where session.count < Self.column {
            let more = songs.take(tracks(source))
            guard !more.isEmpty else { continue }
            session += more
            basis.append(source.basis)
        }
        add(.listening, "Start listening", subtitle: "Based on your " + basis.formatted(.list(type: .and)),
            .songs(session), count: session.count)

        if let feature {
            add(.feature, "Made for you", .feature(feature), count: 1)
        }
        let replays = songs.take(tracks(.onRepeat))
        add(.onRepeat, "On repeat", .covers(replays), count: replays.count)
        let older = songs.take(tracks(.jumpBack))
        add(.jumpBack, "Jump back in", .covers(older), count: older.count)

        var artists: [TopArtist] = []
        if case .artists(let top) = content(.topArtists) {
            var seen = Set<String>()
            var ids = Set<String>()
            artists = top.filter { artist in
                guard !artist.name.isBlank, seen.insert(artist.name.nameKey).inserted else { return false }
                return artist.id.map { ids.insert($0).inserted } ?? true
            }
        }
        let seed = artists.first { $0.id != nil }
        add(.topArtists, "Your favorite artists", .artists(artists), count: artists.count)

        // Last, so a page that answers late moves nothing the listener is looking at.
        if let seed, let artist, !artist.blocked, [artist.id, artist.channelID].contains(seed.id) {
            let releases = Self.releases(of: artist)
            add(.releases, seed.name, subtitle: "Discover more from", .releases(releases, by: artist), count: releases.count)
            let related = Self.related(to: artist, besides: artists)
            add(.related, seed.name, subtitle: "More like", .related(related, to: artist), count: related.count)
        }
        self.shelves = shelves
        self.artists = artists
        self.seed = seed
        played = heard + tracks(.onRepeat) + tracks(.jumpBack)
    }

    private static func releases(of artist: ArtistPage) -> [BrowseCard] {
        var ids = Set<String>(), names = Set<[String]>()
        return (artist.albums + artist.singles).filter { release in
            !release.title.isBlank && ids.insert(release.id).inserted
                && names.insert([release.title.songKey, release.type ?? ""]).inserted
        }.map(\.card)
    }

    /// Never the artist under another id, nor anyone already among the listener's favorites.
    private static func related(to artist: ArtistPage, besides known: [TopArtist]) -> [BrowseCard] {
        var ids = Set(known.compactMap(\.id) + [artist.id] + [artist.channelID].compactMap { $0 })
        var names = Set((known.map(\.name) + [artist.name]).map(\.nameKey))
        return artist.related.filter { other in
            !other.name.isBlank && ids.insert(other.id).inserted && names.insert(other.name.nameKey).inserted
        }.map(\.card)
    }
}

/// The kinds of shelves Home holds, as filters. Only those it has are offered.
enum HomeFilter: String, CaseIterable, Identifiable {
    case all, songs, mixes, artists

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .songs: "Songs"
        case .mixes: "Mixes"
        case .artists: "Artists"
        }
    }

    func holds(_ shelf: PersonalHome.Shelf) -> Bool {
        switch (self, shelf.content) {
        case (.all, _), (.songs, .recents), (.songs, .covers), (.songs, .songs), (.mixes, .mixes), (.mixes, .feature),
             (.artists, .artists), (.artists, .releases), (.artists, .related):
            true
        default:
            false
        }
    }

    /// All, then every kind `home` has a shelf of.
    static func available(in home: PersonalHome) -> [HomeFilter] {
        allCases.filter { filter in filter == .all || home.shelves.contains(where: filter.holds) }
    }
}

/// The compact grid Home opens with: liked songs first, then the listener's playlists, albums they played and the artists
/// they play most. Only what is there: no tile stands in for a missing one.
enum HomeTile: Identifiable, Equatable {
    case liked
    case playlist(PlaylistSummary)
    /// `song`: the one played from it, for its art.
    case album(id: String, title: String, song: Track)
    case artist(TopArtist)

    static let limit = 8
    /// How many of each come before any more of the others.
    private static let playlistShare = 3, albumShare = 2, artistShare = 2

    var id: String {
        switch self {
        case .liked: "liked"
        case .playlist(let playlist): "playlist.\(playlist.id)"
        case .album(let id, _, _): "album.\(id)"
        case .artist(let artist): "artist.\(artist.id ?? artist.name)"
        }
    }

    var title: String {
        switch self {
        case .liked: "Liked Songs"
        case .playlist(let playlist): playlist.name
        case .album(_, let title, _): title
        case .artist(let artist): artist.name
        }
    }

    var route: BrowseRoute {
        switch self {
        case .liked: .liked
        case .playlist(let playlist): .localPlaylist(playlist.id)
        case .album(let id, _, _): .album(id)
        case .artist(let artist): artist.route
        }
    }

    /// Only include Liked Songs when the server has confirmed songs are present.
    static func collect(hasLikes: Bool, playlists: [PlaylistSummary], home: PersonalHome) -> [HomeTile] {
        let playlists = playlists.filter { $0.count > 0 && !$0.name.isBlank }.map(HomeTile.playlist)
        var seen = Set<String>()
        let albums = home.played.compactMap { song -> HomeTile? in
            guard let id = song.albumID, let title = song.album, !title.isBlank, seen.insert(id).inserted else { return nil }
            return .album(id: id, title: title, song: song)
        }
        let artists = home.artists.map(HomeTile.artist)
        var room = limit - (hasLikes ? 1 : 0)
        var counts = [0, 0, 0]
        let kinds = [playlists, albums, artists]
        // Everyone's share first, then whatever still fits, in the same order.
        for shares in [[playlistShare, albumShare, artistShare], kinds.map(\.count)] {
            for (index, kind) in kinds.enumerated() {
                let more = min(max(min(shares[index], kind.count) - counts[index], 0), room)
                counts[index] += more
                room -= more
            }
        }
        return (hasLikes ? [.liked] : []) + zip(kinds, counts).flatMap { $0.prefix($1) }
    }
}

extension TopArtist {
    /// Their page, else a search for their name.
    var route: BrowseRoute { id.map(BrowseRoute.artist) ?? .search(name) }
}

/// Hands out each song once: the same id, or the same title by the same artist, is the same song.
private struct UniqueSongs {
    private var ids = Set<String>()
    private var names = Set<[String]>()

    mutating func take(_ tracks: [Track]) -> [Track] {
        tracks.filter { track in
            guard ids.insert(track.id).inserted else { return false }
            return track.title.isBlank || names.insert([track.title.songKey, track.artist.songKey]).inserted
        }
    }
}

extension String {
    fileprivate var isBlank: Bool { allSatisfy(\.isWhitespace) }

    /// A title as it is compared.
    fileprivate var songKey: String {
        folding(options: [.caseInsensitive, .widthInsensitive], locale: nil).trimmingCharacters(in: .whitespaces)
    }

    /// An artist's name as the server compares it (`blocklist.key`): no case, punctuation or spaces, and no " - Topic" or
    /// "VEVO" of their channels.
    var nameKey: String {
        let name = trimmingCharacters(in: .whitespaces)
            .replacing(/\s+-\s+topic$/.ignoresCase(), with: "")
            .replacing(/\s*VEVO$/, with: "")
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        let letters = String(String.UnicodeScalarView(name.unicodeScalars.filter {
            $0.properties.isAlphabetic || $0.properties.numericType != nil
        }))
        return letters.isEmpty ? name.trimmingCharacters(in: .whitespaces) : letters
    }
}

// MARK: - The artist Home opens up

/// The page of the listener's top artist, for Home's last shelves: one artist, asked for once per server. Home never
/// waits for it, and an answer for another artist or server is dropped (`PageModel`).
@MainActor
@Observable
final class HomeArtistModel {
    private typealias Key = PageModel<ArtistPage>.Key

    private var pages = PageModel<ArtistPage>()
    @ObservationIgnored private var asked: Key?

    func page(of artist: TopArtist?, on server: ServerAddress) -> ArtistPage? {
        guard let id = artist?.id else { return nil }
        return pages.state(for: Key(server: server, id: id)).value
    }

    /// Detach an outstanding page when the server stops recommending this artist, even temporarily.
    func discardUnlessCurrent(_ artist: TopArtist?, on server: ServerAddress) {
        guard let asked, asked.server != server || asked.id != artist?.id else { return }
        self.asked = nil
        pages = PageModel<ArtistPage>()
    }

    /// Asks for the page unless it was asked for already.
    @discardableResult
    func load(_ artist: TopArtist?, using api: ReefAPI) -> Task<Void, Never>? {
        discardUnlessCurrent(artist, on: api.server)
        guard let id = artist?.id, asked != Key(server: api.server, id: id) else { return nil }
        asked = Key(server: api.server, id: id)
        // No page owns it: leaving Home never ends it half way.
        return Task { [pages] in await pages.load(id, using: api) { api in try await api.artist(id) } }
    }

    /// Another visit to Home: a page that failed may be asked for again.
    func retryIfFailed() {
        if case .failed = pages.state { asked = nil }
    }

    /// A pull to refresh: asks again, showing what there is until then. One still on its way will do.
    @discardableResult
    func reload(_ artist: TopArtist?, using api: ReefAPI) -> Task<Void, Never>? {
        discardUnlessCurrent(artist, on: api.server)
        guard asked != nil, !pages.state.isPending else { return nil }
        asked = nil
        return load(artist, using: api)
    }
}
