import SwiftUI

/// The listener's own music: Reef's initial and filters stay pinned above the shortcuts and personal
/// shelves (`PersonalHome`). What isn't theirs (charts, moods, YouTube Music's shelves) is Search's.
struct HomeView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistStore.self) private var playlists
    @Environment(\.openSearch) private var openSearch
    @Bindable var model: HomeModel
    @State private var picked = HomeFilter.all

    var body: some View {
        let server = settings.address
        let feed = model.feed(on: server)
        let history = model.history.history(on: server)
        let home = personalHome(feed.value, history: history.value)
        let filters = HomeFilter.available(in: home)
        // A kind Home no longer has (or another server's) shows everything again.
        let filter = filters.contains(picked) ? picked : .all
        ScrollViewReader { proxy in
            ScrollView {
                // One lazy stack for the shelves: a lazy stack nested in another stack can measure a sideways shelf as
                // empty.
                LazyVStack(alignment: .leading, spacing: 28) {
                    if filter == .all {
                        HomeTileGrid(tiles: tiles(home))
                    }
                    shelves(feed, home: home, historyIsPending: history.isPending, filter: filter)
                    if filter == .all {
                        HomeShortcuts(feed: feed.value)
                    }
                }
                .id("home.top")
                .padding(.top, ReefTheme.Gap.sm)
                .padding(.bottom, ReefTheme.Gap.lg)
                // Home shows Spotify art without the Spotify mark beside it (the menus still open it there).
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
        // Fresh on every return; the loads are the models', so they go on when the page is left.
        .onAppear {
            model.artist.retryIfFailed()
            model.refresh(using: settings.api)
            model.history.load(using: settings.api)
        }
        .onChange(of: home.seed?.id, initial: true) {
            model.artist.discardUnlessCurrent(home.seed, on: server)
        }
        // The grid is made of the Library's lists, which that tab may not have loaded yet.
        .task(id: server) { await loadLibrary(refreshing: false) }
        .errorAlert($model.message)
    }

    private func personalHome(_ feed: HomeFeed?, history: ListeningHistory?) -> PersonalHome {
        let server = settings.address
        var recents: [Track] = []
        if let feed, let history {
            recents = history.songs(in: feed) { library.isKept($0, on: server) }
        }
        let home = PersonalHome(feed: feed, recents: recents)
        guard let page = model.artist.page(of: home.seed, on: server) else { return home }
        return PersonalHome(feed: feed, recents: recents, artist: page)
    }

    private func tiles(_ home: PersonalHome) -> [HomeTile] {
        HomeTile.collect(hasLikes: library.liked(on: settings.address).value?.isEmpty == false,
                         playlists: playlists.summaries(on: settings.address).value ?? [], home: home)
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
        }
        .padding(.vertical, ReefTheme.Gap.xs)
        .background(ReefTheme.canvas)
    }

    @ViewBuilder
    private func shelves(_ state: LoadState<HomeFeed>, home: PersonalHome, historyIsPending: Bool,
                         filter: HomeFilter) -> some View {
        switch state {
        case .idle, .loading:
            loading
        case .failed(let message):
            LoadFailedView(title: "Home Didn't Load", message: message, isPage: false, retry: retry)
        case .loaded(let feed):
            if home.shelves.isEmpty {
                if historyIsPending {
                    loading
                } else {
                    coldStart
                }
            }
            ForEach(home.shelves.filter(filter.holds)) { shelf in
                HomeShelfView(shelf: shelf, model: model)
            }
            if feed.stale {
                Label("Home is still updating.", systemImage: "clock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
        }
    }

    private var loading: some View {
        ProgressView("Loading Home")
            .frame(maxWidth: .infinity)
            .padding(.vertical, ReefTheme.Gap.xl)
    }

    /// Nothing of the listener's yet: what fills Home and a way to start, never somebody else's music in its place.
    private var coldStart: some View {
        ContentUnavailableView {
            Label("Home Starts With What You Play", systemImage: "music.note.house")
        } description: {
            Text("Play and like a few songs, and your mixes, recents and favorite artists show up here.")
        } actions: {
            Button("Find Music", action: openSearch)
                .buttonStyle(.reefProminent)
                .accessibilityHint("Opens Search, ready to type")
                .accessibilityIdentifier("home.empty.search")
        }
    }

    // MARK: - Loading

    /// The lists behind the grid; unless `refreshing`, only those that aren't here.
    private func loadLibrary(refreshing: Bool) async {
        let api = settings.api
        let needsSongs = refreshing || library.liked(on: api.server).value == nil
        let needsLists = refreshing || playlists.summaries(on: api.server).value == nil
        async let songs: Void? = needsSongs ? library.load(using: api) : nil
        async let lists: Void? = needsLists ? playlists.loadList(using: api) : nil
        _ = await (songs, lists)
    }

    private func reload() async {
        let api = settings.api
        let history = model.history.load(using: api)
        async let lists: Void = loadLibrary(refreshing: true)
        await model.load(using: api)
        await history.value
        _ = await lists
        guard api.server == settings.address else { return }
        model.artist.reload(PersonalHome(feed: model.feed(on: api.server).value).seed, using: api)
    }

    private func retry() {
        Task { await reload() }
    }
}

// MARK: - The grid

/// Up to eight compact shortcuts, two to a row (one at accessibility text sizes).
private struct HomeTileGrid: View {
    let tiles: [HomeTile]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if !tiles.isEmpty {
            let columns = Array(repeating: GridItem(.flexible(), spacing: ReefTheme.Gap.sm),
                                count: typeSize.isAccessibilitySize ? 1 : 2)
            LazyVGrid(columns: columns, spacing: ReefTheme.Gap.sm) {
                ForEach(tiles) { HomeTileLink(tile: $0) }
            }
            .padding(.horizontal)
        }
    }
}

/// One of the listener's collections, albums or artists: its art, then its name; it opens its page.
private struct HomeTileLink: View {
    @Environment(ServerSettings.self) private var settings
    let tile: HomeTile
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        NavigationLink(value: tile.route) {
            CompactTile(title: tile.title) { art }
        }
        .buttonStyle(.plain)
        .spotifyArtworkAccessibility(artworkMatch)
        .accessibilityIdentifier("home.tile.\(tile.id)")
        .contextMenu {
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }

    @ViewBuilder
    private var art: some View {
        switch tile {
        case .liked:
            CollectionArt(kind: .liked, cornerRadius: 0)
        case .playlist(let playlist):
            ArtworkView(url: cover(playlist.coverTrackID), cornerRadius: 0)
        case .album(_, let title, let song):
            ArtworkView(url: cover(song.id), identity: .album(title: title, artist: song.artist), cornerRadius: 0,
                        provenance: $artworkMatch)
        case .artist(let artist):
            ArtworkView(url: cover(artist.coverTrackID), identity: .artist(artist.name), artist: .tile(artist.id),
                        isCircle: true, provenance: $artworkMatch)
                .padding(2)
        }
    }

    private func cover(_ trackID: String?) -> URL? {
        trackID.flatMap { settings.api.artworkURL(for: $0, size: ArtworkSize.row) }
    }
}

/// Small art flush to the left, then a name of up to two lines, on a matte tile.
private struct CompactTile<Art: View>: View {
    let title: String
    @ViewBuilder let art: () -> Art
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize

    private let side: CGFloat = 48

    var body: some View {
        HStack(spacing: ReefTheme.Gap.sm) {
            art()
                .frame(width: side, height: side)
            Text(title)
                .font(.footnote.bold())
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                // Two lines of the larger text sizes still fit the tile.
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
        }
        .padding(.trailing, ReefTheme.Gap.xs)
        .frame(maxWidth: .infinity, minHeight: side)
        .background(ReefTheme.fill)
        .clipShape(RoundedRectangle(cornerRadius: ReefTheme.Radius.cover, style: .continuous))
        .opacity(isEnabled ? 1 : 0.5)
        .contentShape(Rectangle())
    }
}

/// At the foot of Home, after the music: the kept songs, a shuffled play of the liked ones and the server's settings.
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
                tile("Kept Songs", .kept) { openRoute(.kept) }
                    .accessibilityIdentifier("home.shortcut.kept")
                tile("Shuffle Liked", .shuffle) {
                    guard let start = liked.indices.randomElement() else { return }
                    playback.setShuffle(true)
                    playback.play(liked, startingAt: start)
                }
                .disabled(liked.isEmpty)
                .accessibilityHint(liked.isEmpty ? "Like a few songs first" : "Plays your liked songs shuffled")
                .accessibilityIdentifier("home.shortcut.shuffleLiked")
                tile("Server & Services", .server, action: openSettings)
                    .accessibilityIdentifier("home.shortcut.settings")
            }
        }
        .padding(.horizontal)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Shortcuts")
    }

    private func tile(_ title: String, _ art: CollectionArt.Kind, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CompactTile(title: title) { CollectionArt(kind: art, cornerRadius: 0) }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Shelves

/// One of Home's shelves, drawn by its kind.
struct HomeShelfView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(PlaybackController.self) private var playback
    let shelf: PersonalHome.Shelf
    let model: HomeModel

    var body: some View {
        switch shelf.content {
        case .mixes(let mixes):
            CardRow {
                heading
            } cards: {
                ForEach(mixes, id: \.self) { MixCard(mix: $0, model: model) }
            }
        case .recents(let tracks):
            CardRow {
                ShelfHeading(title: shelf.title) {
                    if tracks.count > PersonalHome.recentsShown {
                        showAll(tracks)
                    }
                }
            } cards: {
                ForEach(tracks.prefix(PersonalHome.recentsShown).indices, id: \.self) { index in
                    RecentCard(queue: tracks, index: index)
                }
            }
        case .covers(let tracks):
            CardRow {
                ShelfHeading(title: shelf.title, subtitle: shelf.subtitle) { playAll(tracks) }
            } cards: {
                ForEach(tracks.indices, id: \.self) { index in
                    TrackCard(queue: tracks, index: index)
                }
            }
        case .songs(let tracks):
            VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                ShelfHeading(title: shelf.title, subtitle: shelf.subtitle) { playAll(tracks) }
                SongColumns(tracks: tracks)
            }
        case .feature(let mix):
            VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                heading
                FeaturedMixCard(mix: mix, model: model)
                    .padding(.horizontal)
            }
        case .artists(let artists):
            CardRow {
                heading
            } cards: {
                ForEach(artists, id: \.self) { TopArtistCard(artist: $0) }
            }
            // Fetch a single page only when the artist shelf comes into view.
            .task(id: artists.first { $0.id != nil }?.id) {
                guard !Task.isCancelled else { return }
                model.artist.load(artists.first { $0.id != nil }, using: settings.api)
            }
        case .releases(let cards, let artist):
            CardRow {
                ArtistHeading(lead: shelf.subtitle ?? "", name: shelf.title, artist: artist)
            } cards: {
                ForEach(cards) { BrowseCardLink(card: $0, artist: artist.name, shelf: cards) }
            }
        case .related(let cards, let artist):
            CardRow {
                ArtistHeading(lead: shelf.subtitle ?? "", name: shelf.title, artist: artist)
            } cards: {
                ForEach(cards) { BrowseCardLink(card: $0, shelf: cards) }
            }
        }
    }

    private var heading: some View {
        ShelfHeading(title: shelf.title, subtitle: shelf.subtitle) { EmptyView() }
    }

    private func showAll(_ tracks: [Track]) -> some View {
        NavigationLink(value: BrowseRoute.recents(tracks)) {
            Text("Show all")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ReefTheme.muted)
                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -ReefTheme.Gap.sm)
        .accessibilityLabel("Show all recents")
        .accessibilityIdentifier("home.recents.all")
    }

    /// Beside a song shelf's name.
    private func playAll(_ tracks: [Track]) -> some View {
        Button("Play All", systemImage: "play.circle") {
            playback.play(tracks, startingAt: 0)
        }
        .labelStyle(.iconOnly)
        .font(.title2)
        .foregroundStyle(ReefTheme.muted)
        .buttonStyle(.reefIcon)
        .accessibilityLabel("Play all of \(shelf.title)")
        // The 44 pt target reaches into the space around the heading instead of pushing the songs down.
        .padding(.vertical, -ReefTheme.Gap.sm)
        .padding(.trailing, -10)
    }
}

/// A heading over a sideways row of cards.
private struct CardRow<Heading: View, Cards: View>: View {
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let cards: () -> Cards

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            heading()
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: ReefTheme.Gap.lg) {
                    cards()
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }
    }
}

/// Whose shelf it is: their portrait, a few small words and their name; it opens their page.
private struct ArtistHeading: View {
    let lead: String
    let name: String
    let artist: ArtistPage
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        NavigationLink(value: BrowseRoute.artist(artist.id)) {
            HStack(spacing: ReefTheme.Gap.md) {
                ArtworkView(url: artist.thumb, identity: .artist(artist.name), artist: .page(artist), isCircle: true,
                            provenance: $artworkMatch)
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(lead)
                        .font(.footnote)
                        .foregroundStyle(ReefTheme.muted)
                    Text(name)
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(lead) \(name)")
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isHeader)
        .accessibilityHint("Opens the artist")
        .spotifyArtworkAccessibility(artworkMatch)
        .contextMenu {
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
        .padding(.horizontal)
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
        NavigationLink(value: artist.route) {
            CardTile(artwork: artist.coverTrackID.flatMap { settings.api.artworkURL(for: $0, size: ArtworkSize.card) },
                     identity: .artist(artist.name), artist: .tile(artist.id), title: artist.name, isCircle: true,
                     provenance: $artworkMatch)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("home.artist.\(artist.id ?? artist.name)")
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

/// A song played lately, small: it plays again, the ones played before it after it.
private struct RecentCard: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var typeSize
    let queue: [Track]
    let index: Int
    @State private var artworkMatch: SpotifyArtworkMatch?

    private var track: Track { queue[index] }

    var body: some View {
        let side: CGFloat = typeSize.isAccessibilitySize ? 150 : 86
        Button {
            playback.play(queue, startingAt: index)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                ArtworkView(url: artwork(track), identity: .track(track), cornerRadius: ReefTheme.Radius.cover,
                            provenance: $artworkMatch) {
                    queue.following(index, limit: ArtworkPreload.cardCount).map {
                        ArtworkPreload(url: artwork($0), identity: .track($0))
                    }
                }
                .frame(width: side, height: side)
                .padding(.bottom, ReefTheme.Gap.xs)
                Text(track.title.isEmpty ? "Untitled" : track.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                if !track.artist.isEmpty {
                    Text(track.artist)
                        .font(.footnote)
                        .foregroundStyle(ReefTheme.muted)
                }
            }
            .lineLimit(1)
            .frame(width: side, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("recent.\(track.id)")
        .accessibilityHint("Plays this song")
        .spotifyArtworkAccessibility(artworkMatch)
        .contextMenu {
            TrackActions(track: track)
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }

    private func artwork(_ track: Track) -> URL? {
        settings.api.artworkURL(for: track.id, size: ArtworkSize.row)
    }
}

/// Everything in Recents, on its own page.
struct RecentsView: View {
    let tracks: [Track]

    var body: some View {
        List(tracks.indices, id: \.self) { index in
            TrackRow(queue: tracks, index: index)
                .reefRow()
        }
        .reefList()
        .navigationTitle("Recents")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Starts a mix's radio, for both of its cards.
private struct MixStarter {
    let mix: MixSeed
    let model: HomeModel
    let settings: ServerSettings
    let playback: PlaybackController

    @MainActor
    func callAsFunction() {
        let api = settings.api
        let revision = playback.commandRevision
        Task {
            await model.startMix(mix, using: api, playback: playback, revision: revision) { settings.address }
        }
    }
}

/// One of "Your top mixes": starts the seed's radio.
struct MixCard: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    let mix: MixSeed
    let model: HomeModel

    var body: some View {
        Button {
            MixStarter(mix: mix, model: model, settings: settings, playback: playback)()
        } label: {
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
}

/// "Made for you": one mix across the page, on its cover's colour, with Play and the menu of the song it starts from.
private struct FeaturedMixCard: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    let mix: MixSeed
    let model: HomeModel
    @State private var tint: ArtworkTint?

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            HStack(alignment: .top, spacing: ReefTheme.Gap.md) {
                let credit = mix.seed.artists.first { $0.name.nameKey == mix.name.nameKey }
                NavigationLink(value: credit?.id.map(BrowseRoute.artist) ?? .search(mix.name)) {
                    ArtworkView(url: settings.api.artworkURL(for: mix.seed.id, size: ArtworkSize.card),
                                cornerRadius: ReefTheme.Radius.cover, tint: $tint)
                        .frame(width: 88, height: 88)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Explore \(mix.name)")
                .accessibilityIdentifier("home.feature.artist")
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(mix.name) Mix")
                        .font(.callout.bold())
                        .foregroundStyle(.white)
                    Text("Radio from “\(mix.seed.title)”")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .lineLimit(3)
                Spacer(minLength: 0)
                TrackMenu(track: mix.seed)
                    .tint(.white)
                    // The glyph, not its 44 pt frame, stands in the card's corner.
                    .padding(.top, -ReefTheme.Gap.md)
                    .padding(.trailing, -ReefTheme.Gap.sm)
            }
            HStack(alignment: .bottom, spacing: ReefTheme.Gap.md) {
                if !mix.with.isEmpty {
                    Text("With \(mix.with.formatted(.list(type: .and)))")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(3)
                }
                Spacer(minLength: 0)
                play
            }
        }
        .padding(ReefTheme.Gap.lg)
        .background(tint?.color ?? ReefTheme.surface,
                    in: RoundedRectangle(cornerRadius: ReefTheme.Radius.card, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.feature")
    }

    private var play: some View {
        Button {
            MixStarter(mix: mix, model: model, settings: settings, playback: playback)()
        } label: {
            Group {
                if model.loadingMix == mix.seed.id {
                    ProgressView()
                        .tint(.black)
                } else {
                    Image(systemName: "play.fill")
                        .font(.title3)
                        .foregroundStyle(.black)
                }
            }
            .frame(width: 48, height: 48)
            .background(.white, in: Circle())
        }
        .buttonStyle(.reefIcon(width: 48, height: 48))
        .accessibilityLabel("Start radio: \(mix.name) mix")
        .accessibilityIdentifier("mix.\(mix.seed.id)")
    }
}
