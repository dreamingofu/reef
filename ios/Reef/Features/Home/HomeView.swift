import SwiftUI

/// The kinds of shelves Home holds, as filters. Only those the server sent are offered.
enum HomeFilter: String, CaseIterable, Identifiable {
    case all, songs, mixes, artists, albums, moods

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .songs: "Songs"
        case .mixes: "Mixes"
        case .artists: "Artists"
        case .albums: "Albums & Playlists"
        case .moods: "Moods"
        }
    }

    func holds(_ shelf: HomeShelf) -> Bool {
        switch (self, shelf.content) {
        case (.all, _), (.songs, .tracks), (.mixes, .seeds), (.artists, .artists), (.albums, .cards), (.moods, .moods):
            true
        default:
            false
        }
    }

    /// All, then every kind `feed` has a shelf of.
    static func available(in feed: HomeFeed?) -> [HomeFilter] {
        let shelves = feed?.shelves ?? []
        return allCases.filter { filter in filter == .all || shelves.contains(where: filter.holds) }
    }
}

/// Music first: the pinned row of Reef's initial, the filters and Search, then the server's shelves, covers leading.
struct HomeView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(\.openSearch) private var openSearch
    @Bindable var model: HomeModel
    @State private var picked = HomeFilter.all

    var body: some View {
        let feed = model.feed(on: settings.address)
        let filters = HomeFilter.available(in: feed.value)
        // A kind the server no longer sends (or another server's) shows everything again.
        let filter = filters.contains(picked) ? picked : .all
        ScrollViewReader { proxy in
            ScrollView {
                // One lazy stack for the shelves: a lazy stack nested in another stack can measure a sideways shelf as
                // empty.
                LazyVStack(alignment: .leading, spacing: 28) {
                    shelves(feed, filter: filter)
                }
                .id("home.top")
                .padding(.top, ReefTheme.Gap.sm)
                .padding(.bottom, ReefTheme.Gap.lg)
                // Home shows Spotify art without the Spotify mark beside it (VoiceOver and the menus still say it).
                .environment(\.showsSpotifyGlyph, false)
            }
            .scrollIndicators(.hidden)
            .refreshable(action: reload)
            .onChange(of: filter) { proxy.scrollTo("home.top", anchor: .top) }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            header(filters, selected: filter)
        }
        .reefCanvas()
        .navigationTitle("Home")
        .toolbarVisibility(.hidden, for: .navigationBar)
        // Fresh on every return; the load itself is the model's, so it goes on when the page is left.
        .onAppear { model.refresh(using: settings.api) }
        .errorAlert($model.message)
    }

    private func header(_ filters: [HomeFilter], selected: HomeFilter) -> some View {
        HStack(spacing: ReefTheme.Gap.xs) {
            ReefInitialButton()
                .padding(.leading)
            ScrollView(.horizontal) {
                HStack(spacing: ReefTheme.Gap.sm) {
                    ForEach(filters) { filter in
                        ChipButton(title: filter.title, isSelected: filter == selected) {
                            picked = filter
                        }
                        .accessibilityIdentifier("home.filter.\(filter.rawValue)")
                    }
                }
            }
            .scrollIndicators(.hidden)
            Button("Search", systemImage: "magnifyingglass", action: openSearch)
                .labelStyle(.iconOnly)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .buttonStyle(.reefIcon)
                .accessibilityHint("Opens Search, ready to type")
                .accessibilityIdentifier("home.search")
                .padding(.trailing, 6)
        }
        .padding(.vertical, ReefTheme.Gap.xs)
        .background(ReefTheme.canvas)
    }

    /// The server's shelves. The shortcuts come after the first two (or alone, while there are none).
    @ViewBuilder
    private func shelves(_ state: LoadState<HomeFeed>, filter: HomeFilter) -> some View {
        switch state {
        case .idle, .loading:
            ProgressView("Loading Home")
                .frame(maxWidth: .infinity)
                .padding(.vertical, ReefTheme.Gap.xl)
            HomeShortcuts(feed: nil)
        case .failed(let message):
            LoadFailedView(title: "Home Didn't Load", message: message, isPage: false, retry: retry)
            HomeShortcuts(feed: nil)
        case .loaded(let feed) where feed.shelves.isEmpty:
            ContentUnavailableView("Nothing Here Yet", systemImage: "house",
                                   description: Text("Play and like a few songs, and Home fills up."))
            HomeShortcuts(feed: feed)
        case .loaded(let feed):
            let shown = feed.shelves.filter(filter.holds)
            // Songs lead as covers once; further song shelves are rows.
            let covers = feed.shelves.first { HomeFilter.songs.holds($0) }?.id
            ForEach(shown) { shelf in
                HomeShelfView(shelf: shelf, model: model, showsRows: shelf.id != covers)
                if filter == .all, shelf.id == (shown.count > 1 ? shown[1] : shown[0]).id {
                    HomeShortcuts(feed: feed)
                }
            }
            if feed.stale {
                Label("More shelves are on their way.", systemImage: "clock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
        }
    }

    private func reload() async {
        await model.load(using: settings.api)
    }

    private func retry() {
        Task { await reload() }
    }
}

/// Four shortcuts into what Reef already does: the liked and kept lists, a shuffled play of the liked songs, and the
/// server's settings. Under Home's leading shelves.
struct HomeShortcuts: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @Environment(\.openRoute) private var openRoute
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Home's answer, for the YouTube songs the liked ones play as. Until it is here only those that need no link play.
    let feed: HomeFeed?

    var body: some View {
        let server = settings.address
        let liked = (feed ?? HomeFeed(shelves: [], links: [:])).playable(library.liked(on: server).value ?? []) {
            library.isKept($0, on: server)
        }
        let columns = Array(repeating: GridItem(.flexible(), spacing: ReefTheme.Gap.sm),
                            count: typeSize.isAccessibilitySize ? 1 : 2)
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            SectionTitle("Shortcuts")
            LazyVGrid(columns: columns, spacing: ReefTheme.Gap.sm) {
                ShortcutTile(title: "Liked Songs", art: .liked) {
                    openRoute(.liked)
                }
                .accessibilityIdentifier("home.shortcut.liked")
                ShortcutTile(title: "Kept Songs", art: .kept) {
                    openRoute(.kept)
                }
                .accessibilityIdentifier("home.shortcut.kept")
                ShortcutTile(title: "Shuffle Liked", art: .shuffle) {
                    guard let start = liked.indices.randomElement() else { return }
                    playback.setShuffle(true)
                    playback.play(liked, startingAt: start)
                }
                .disabled(liked.isEmpty)
                .accessibilityHint(liked.isEmpty ? "Like a few songs first" : "Plays your liked songs shuffled")
                .accessibilityIdentifier("home.shortcut.shuffleLiked")
                ShortcutTile(title: "Server & Services", art: .server, action: openSettings)
                    .accessibilityIdentifier("home.shortcut.settings")
            }
        }
        .padding(.horizontal)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Shortcuts")
        // Shuffle Liked needs the liked list; the Library tab may not have loaded it yet.
        .task(id: settings.address) {
            if library.liked(on: settings.address).value == nil {
                await library.load(using: settings.api)
            }
        }
    }
}

/// One shortcut: its mark as a small cover, then its name, on a matte tile.
private struct ShortcutTile: View {
    let title: String
    let art: CollectionArt.Kind
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: ReefTheme.Gap.sm) {
                CollectionArt(kind: art, cornerRadius: 0)
                    .frame(width: 52, height: 52)
                Text(title)
                    .font(.footnote.bold())
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(ReefTheme.fill)
            .clipShape(RoundedRectangle(cornerRadius: ReefTheme.Radius.cover, style: .continuous))
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One Home shelf, drawn by its kind.
struct HomeShelfView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    let shelf: HomeShelf
    let model: HomeModel
    /// Songs as rows, three to a column, instead of covers.
    var showsRows = false

    var body: some View {
        switch shelf.content {
        case .tracks(let tracks) where showsRows:
            VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                ShelfHeading(title: shelf.title, subtitle: subtitle) { songActions(tracks) }
                SongColumns(tracks: tracks)
            }
        case .tracks(let tracks):
            ShelfSection(title: shelf.title, subtitle: subtitle) {
                songActions(tracks)
            } content: {
                ForEach(tracks.indices, id: \.self) { index in
                    TrackCard(queue: tracks, index: index)
                }
            }
        case .cards(let cards):
            let queue = cards.compactMap(\.track)
            ShelfSection(title: shelf.title, subtitle: subtitle) {
                ForEach(cards) { card in
                    BrowseCardLink(card: card, queue: queue, shelf: cards)
                }
            }
        case .artists(let artists):
            ShelfSection(title: shelf.title) {
                ForEach(artists, id: \.self) { artist in
                    TopArtistCard(artist: artist)
                }
            }
        case .seeds(let seeds):
            ShelfSection(title: shelf.title, subtitle: "Radio from artists you play") {
                ForEach(seeds, id: \.self) { mix in
                    MixCard(mix: mix, model: model)
                }
            }
        case .moods(let tiles):
            ShelfSection(title: shelf.title) {
                ForEach(tiles, id: \.self) { tile in
                    NavigationLink(value: tile.route) {
                        CardTile(artwork: tile.art, title: tile.label)
                    }
                    .buttonStyle(.plain)
                }
            }
        case .unsupported:
            EmptyView()
        }
    }

    private var subtitle: String? {
        shelf.source == "ytmusic" ? "From YouTube Music" : nil
    }

    /// Beside a song shelf's name: its whole playlist when it has one, and Play.
    private func songActions(_ tracks: [Track]) -> some View {
        HStack(spacing: 0) {
            if let list = shelf.playlistID {
                NavigationLink(value: BrowseRoute.remotePlaylist(list)) {
                    Text("See all")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ReefTheme.muted)
                        .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button("Play All", systemImage: "play.circle") {
                playback.play(tracks, startingAt: 0)
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            .foregroundStyle(ReefTheme.muted)
            .buttonStyle(.reefIcon)
            .accessibilityLabel("Play all of \(shelf.title)")
        }
        // The 44 pt targets reach into the space around the heading instead of pushing the songs down.
        .padding(.vertical, -ReefTheme.Gap.sm)
        .padding(.trailing, -10)
    }
}

/// Songs three to a column, a column at a time, the next one's covers peeking in.
private struct SongColumns: View {
    let tracks: [Track]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = Array(stride(from: 0, to: tracks.count, by: 3))
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: ReefTheme.Gap.md) {
                ForEach(columns, id: \.self) { first in
                    VStack(spacing: ReefTheme.Gap.lg) {
                        ForEach(first..<min(first + 3, tracks.count), id: \.self) { index in
                            TrackRow(queue: tracks, index: index, showsDownload: false)
                        }
                    }
                    .containerRelativeFrame(.horizontal) { width, _ in
                        columns.count > 1 && !typeSize.isAccessibilitySize ? width - 72 : width - 32
                    }
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, ReefTheme.Gap.lg, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
    }
}

/// One of the listener's top artists: its page (or a search for its name), with the photo kept for that page, else its
/// Spotify portrait when the server has a confident match, else the cover of a song of theirs.
struct TopArtistCard: View {
    @Environment(ServerSettings.self) private var settings
    let artist: TopArtist
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        NavigationLink(value: artist.id.map(BrowseRoute.artist) ?? .search(artist.name)) {
            CardTile(artwork: artist.coverTrackID.flatMap { settings.api.artworkURL(for: $0, size: ArtworkSize.card) },
                     identity: .artist(artist.name), artist: .tile(artist.id),
                     title: artist.name,
                     subtitle: artist.count == 1 ? "1 play" : "\(artist.count) plays",
                     isCircle: true, provenance: $artworkMatch)
        }
        .buttonStyle(.plain)
        .contextMenu {
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }
}

/// A song card that plays its shelf from itself.
struct TrackCard: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    let queue: [Track]
    let index: Int
    @State private var artworkMatch: SpotifyArtworkMatch?

    private var track: Track { queue[index] }

    var body: some View {
        Button {
            playback.play(queue, startingAt: index)
        } label: {
            CardTile(artwork: settings.api.artworkURL(for: track.id, size: ArtworkSize.card), identity: .track(track),
                     title: track.title, subtitle: track.artist, provenance: $artworkMatch) {
                queue.following(index, limit: ArtworkPreload.cardCount).map { track in
                    ArtworkPreload(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.card),
                                   identity: .track(track))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("track.\(track.id)")
        .accessibilityHint("Plays this song")
        .contextMenu {
            TrackActions(track: track)
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }
}

/// "Mixed for you": starts the seed's radio.
struct MixCard: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    let mix: MixSeed
    let model: HomeModel

    var body: some View {
        Button(action: start) {
            CardTile(artwork: settings.api.artworkURL(for: mix.seed.id, size: ArtworkSize.card),
                     title: "\(mix.name) Mix",
                     subtitle: mix.with.isEmpty ? "From “\(mix.seed.title)”" : "With \(mix.with.joined(separator: ", "))")
                .overlay(alignment: .topTrailing) {
                    if model.loadingMix == mix.seed.id {
                        ProgressView()
                            .padding(8)
                            .background(.thinMaterial, in: Circle())
                            .padding(6)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Start radio: \(mix.name) mix")
        .accessibilityIdentifier("mix.\(mix.seed.id)")
    }

    private func start() {
        let api = settings.api
        let revision = playback.commandRevision
        Task {
            await model.startMix(mix, using: api, playback: playback, revision: revision) { settings.address }
        }
    }
}
