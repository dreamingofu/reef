import SwiftUI

struct HomeView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(\.openSearch) private var openSearch
    @State private var model = HomeModel()

    var body: some View {
        ScrollView {
            // One lazy stack for the header and the shelves: a lazy stack nested in another stack can measure a
            // sideways shelf as empty.
            LazyVStack(alignment: .leading, spacing: ReefTheme.Gap.xl) {
                // Tight, so the song that plays, every shortcut and the first covers with their captions share the
                // first screen.
                VStack(alignment: .leading, spacing: ReefTheme.Gap.sm) {
                    SearchPillButton(prompt: "Search songs, artists, lyrics or a link", action: openSearch)
                        .accessibilityLabel("Search")
                        .accessibilityHint("Opens Search")
                        .accessibilityIdentifier("home.search")
                    ContinueListeningCard()
                    HomeShortcuts(feed: model.feed(on: settings.address).value)
                }
                .padding(.horizontal)
                .padding(.bottom, -ReefTheme.Gap.xs)
                feed
            }
            .padding(.top, ReefTheme.Gap.xs)
            .padding(.bottom, ReefTheme.Gap.sm)
            // Home shows Spotify art without the Spotify mark beside it (VoiceOver and the menus still say it).
            .environment(\.showsSpotifyGlyph, false)
        }
        .reefCanvas()
        .navigationTitle("Home")
        .toolbarTitleDisplayMode(.inlineLarge)
        .refreshable(action: reload)
        .task(id: settings.address) {
            await model.loadUntilReady(using: settings.api)
        }
        .errorAlert($model.message)
    }

    /// The server's shelves under the header, shortcuts and current track (which never wait for them).
    @ViewBuilder
    private var feed: some View {
        switch model.feed(on: settings.address) {
        case .idle, .loading:
            ProgressView("Loading Home")
                .frame(maxWidth: .infinity)
                .padding(.vertical, ReefTheme.Gap.xl)
        case .failed(let message):
            LoadFailedView(title: "Home Didn't Load", message: message, isPage: false, retry: retry)
        case .loaded(let feed) where feed.shelves.isEmpty:
            ContentUnavailableView("Nothing Here Yet", systemImage: "house",
                                   description: Text("Play and like a few songs, and Home fills up."))
        case .loaded(let feed):
            if feed.stale {
                Label("More shelves are on their way.", systemImage: "clock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
            ForEach(feed.shelves) { shelf in
                HomeShelfView(shelf: shelf, model: model)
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

/// The current track, to pick up where it is: the card opens the player, its button plays or pauses that same
/// track (it never starts a different queue). One compact row; hidden while nothing is queued.
struct ContinueListeningCard: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @Environment(\.openNowPlaying) private var openNowPlaying
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 44
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        if let track = playback.currentTrack {
            HStack(spacing: ReefTheme.Gap.sm) {
                Button(action: openNowPlaying) {
                    HStack(spacing: ReefTheme.Gap.md) {
                        ArtworkView(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.row),
                                    identity: .track(track), cornerRadius: ReefTheme.Radius.thumb,
                                    provenance: $artworkMatch)
                            .frame(width: min(artSide, 64), height: min(artSide, 64))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title.isEmpty ? "Untitled" : track.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                if artworkMatch != nil {
                                    SpotifyGlyph()
                                }
                                Text(caption(track))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Continue listening: \(track.title), \(track.artist), \(playback.status.label)")
                .accessibilityHint("Opens Now Playing")
                .accessibilityIdentifier("home.continue")
                .spotifyArtworkAccessibility(artworkMatch)
                .contextMenu {
                    SpotifyArtworkMenuSection(match: artworkMatch)
                }
                Button(playback.wantsToPlay ? "Pause" : "Resume",
                       systemImage: playback.wantsToPlay ? "pause.fill" : "play.fill",
                       action: playback.togglePlayPause)
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .buttonStyle(.reefIcon)
                    .background(ReefTheme.accent, in: Circle())
                    .accessibilityIdentifier("home.continue.playPause")
            }
            .padding(6)
            .reefSurface(radius: ReefTheme.Radius.control)
        }
    }

    private func caption(_ track: Track) -> String {
        let lead = playback.wantsToPlay ? "Now playing" : "Continue listening"
        return track.artist.isEmpty ? lead : "\(lead) · \(track.artist)"
    }
}

/// Four compact shortcuts into what Reef already does: a shuffled play of the liked songs, the liked and kept lists,
/// and the server's settings.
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
        LazyVGrid(columns: columns, spacing: ReefTheme.Gap.sm) {
            ShortcutTile(title: "Shuffle Liked", systemImage: "shuffle") {
                guard let start = liked.indices.randomElement() else { return }
                playback.setShuffle(true)
                playback.play(liked, startingAt: start)
            }
            .disabled(liked.isEmpty)
            .accessibilityHint(liked.isEmpty ? "Like a few songs first" : "Plays your liked songs shuffled")
            .accessibilityIdentifier("home.shortcut.shuffleLiked")
            ShortcutTile(title: "Liked Songs", systemImage: "heart.fill") {
                openRoute(.liked)
            }
            .accessibilityIdentifier("home.shortcut.liked")
            ShortcutTile(title: "Kept Songs", systemImage: "arrow.down.circle.fill") {
                openRoute(.kept)
            }
            .accessibilityIdentifier("home.shortcut.kept")
            ShortcutTile(title: "Server & Services", systemImage: "server.rack", action: openSettings)
                .accessibilityIdentifier("home.shortcut.settings")
        }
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

/// One shortcut: a red icon beside its name on a matte surface.
private struct ShortcutTile: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var iconWidth: CGFloat = 20

    var body: some View {
        Button(action: action) {
            HStack(spacing: ReefTheme.Gap.sm) {
                Image(systemName: systemImage)
                    .foregroundStyle(ReefTheme.accent)
                    .frame(width: iconWidth)
                    .accessibilityHidden(true)
                Text(title)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(typeSize > .large ? 2 : 1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, ReefTheme.Gap.xs)
            .frame(maxWidth: .infinity, minHeight: ReefTheme.minTap, maxHeight: .infinity)
            .reefSurface(radius: ReefTheme.Radius.cover)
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

    var body: some View {
        switch shelf.content {
        case .tracks(let tracks):
            ShelfSection(title: shelf.title, subtitle: subtitle) {
                HStack(spacing: ReefTheme.Gap.xs) {
                    if let list = shelf.playlistID {
                        NavigationLink(value: BrowseRoute.remotePlaylist(list)) {
                            Text("See All")
                                .font(.subheadline.weight(.semibold))
                                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                                .contentShape(Rectangle())
                        }
                    }
                    Button("Play All", systemImage: "play.circle.fill") {
                        playback.play(tracks, startingAt: 0)
                    }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, ReefTheme.accent)
                    .buttonStyle(.reefIcon)
                    .accessibilityLabel("Play all of \(shelf.title)")
                }
                .foregroundStyle(ReefTheme.accent)
                // The 44 pt targets reach into the space around the heading instead of pushing the covers down.
                .padding(.vertical, -ReefTheme.Gap.sm)
                .padding(.trailing, -10)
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
