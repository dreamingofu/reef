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
                VStack(alignment: .leading, spacing: ReefTheme.Gap.xl) {
                    Text("Music from your Reef server")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .padding(.top, -ReefTheme.Gap.md)
                    SearchPillButton(prompt: "Search songs, artists, lyrics or a link", action: openSearch)
                        .accessibilityLabel("Search")
                        .accessibilityHint("Opens Search")
                        .accessibilityIdentifier("home.search")
                    ContinueListeningCard()
                    HomeShortcuts(feed: model.feed(on: settings.address).value)
                }
                .padding(.horizontal)
                feed
            }
            .padding(.vertical, ReefTheme.Gap.sm)
            // Home shows Spotify art without the Spotify mark beside it (VoiceOver and the menus still say it).
            .environment(\.showsSpotifyGlyph, false)
        }
        .reefCanvas()
        .navigationTitle(HomeGreeting.title(at: .now))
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

/// Home's title: a greeting for the time of day.
enum HomeGreeting {
    static func title(at date: Date, calendar: Calendar = .current) -> String {
        switch calendar.component(.hour, from: date) {
        case 5..<12: "Good Morning"
        case 12..<17: "Good Afternoon"
        case 17..<22: "Good Evening"
        default: "Late Night"
        }
    }
}

/// The current track, to pick up where it is: the card opens the player, its button plays or pauses that same
/// track (it never starts a different queue). Hidden while nothing is queued.
struct ContinueListeningCard: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @Environment(\.openNowPlaying) private var openNowPlaying
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var artSide: CGFloat = 76
    @ScaledMetric(relativeTo: .title3) private var buttonSide: CGFloat = 52
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        if let track = playback.currentTrack {
            VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                SectionTitle("Continue Listening")
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReefTheme.Gap.md))
                    : AnyLayout(HStackLayout(spacing: ReefTheme.Gap.md))
                layout {
                    Button(action: openNowPlaying) {
                        HStack(spacing: ReefTheme.Gap.md) {
                            ArtworkView(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.row),
                                        identity: .track(track), cornerRadius: ReefTheme.Radius.cover,
                                        provenance: $artworkMatch)
                                .frame(width: min(artSide, 120), height: min(artSide, 120))
                            VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
                                Text(track.title.isEmpty ? "Untitled" : track.title)
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                                if !track.artist.isEmpty || artworkMatch != nil {
                                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                                        if artworkMatch != nil {
                                            SpotifyGlyph()
                                        }
                                        Text(track.artist)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                                    }
                                }
                                ProgressView(value: progress)
                                    .tint(ReefTheme.accent)
                                    .accessibilityHidden(true)
                            }
                            .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(track.title), \(track.artist), \(playback.status.label)")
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
                        .font(.title2)
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        .buttonStyle(.reefIcon(width: buttonSide, height: buttonSide))
                        .background(ReefTheme.accent, in: Circle())
                        .accessibilityIdentifier("home.continue.playPause")
                }
                .padding(ReefTheme.Gap.md)
                .reefSurface(ReefTheme.accentSoft)
            }
        }
    }

    private var progress: Double {
        guard let duration = playback.duration, duration > 0 else { return 0 }
        return min(max(playback.elapsed / duration, 0), 1)
    }
}

/// Four shortcuts into what Reef already does: a shuffled play of the liked songs, the liked and kept lists, and
/// the server's settings.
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
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            SectionTitle("Shortcuts")
            let columns = Array(repeating: GridItem(.flexible(), spacing: ReefTheme.Gap.md),
                                count: typeSize.isAccessibilitySize ? 1 : 2)
            LazyVGrid(columns: columns, spacing: ReefTheme.Gap.md) {
                ShortcutTile(title: "Shuffle Liked", systemImage: "shuffle", isPrimary: true) {
                    guard let start = liked.indices.randomElement() else { return }
                    playback.setShuffle(true)
                    playback.play(liked, startingAt: start)
                }
                .disabled(liked.isEmpty)
                .accessibilityHint(liked.isEmpty ? "Like a few songs first" : "Plays your liked songs shuffled")
                .accessibilityIdentifier("home.shortcut.shuffleLiked")
                ShortcutTile(title: "Liked Songs", systemImage: "heart") {
                    openRoute(.liked)
                }
                .accessibilityIdentifier("home.shortcut.liked")
                ShortcutTile(title: "Kept Songs", systemImage: "arrow.down.circle") {
                    openRoute(.kept)
                }
                .accessibilityIdentifier("home.shortcut.kept")
                ShortcutTile(title: "Server & Services", systemImage: "server.rack", action: openSettings)
                    .accessibilityIdentifier("home.shortcut.settings")
            }
        }
        // Shuffle Liked needs the liked list; the Library tab may not have loaded it yet.
        .task(id: settings.address) {
            if library.liked(on: settings.address).value == nil {
                await library.load(using: settings.api)
            }
        }
    }
}

/// A rounded square shortcut: an icon in a circle over its name.
private struct ShortcutTile: View {
    let title: String
    let systemImage: String
    var isPrimary = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @ScaledMetric(relativeTo: .body) private var iconSide: CGFloat = 36

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(isPrimary ? .white : ReefTheme.accent)
                    .frame(width: iconSide, height: iconSide)
                    .background(isPrimary ? ReefTheme.accent : ReefTheme.surface, in: Circle())
                    .accessibilityHidden(true)
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isPrimary ? ReefTheme.onAccentSoft : .primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
            .padding(ReefTheme.Gap.md)
            .reefSurface(isPrimary ? ReefTheme.accentSoft : ReefTheme.surface)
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
                HStack {
                    if let list = shelf.playlistID {
                        NavigationLink("See All", value: BrowseRoute.remotePlaylist(list))
                    }
                    Button("Play All", systemImage: "play.fill") {
                        playback.play(tracks, startingAt: 0)
                    }
                    .labelStyle(.titleAndIcon)
                    .accessibilityLabel("Play all of \(shelf.title)")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } content: {
                ForEach(tracks.indices, id: \.self) { index in
                    TrackCard(queue: tracks, index: index)
                }
            }
        case .cards(let cards):
            let queue = cards.compactMap(\.track)
            ShelfSection(title: shelf.title, subtitle: subtitle) {
                ForEach(cards) { card in
                    BrowseCardLink(card: card, queue: queue)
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

/// One of the listener's top artists: its page (or a search for its name), with its Spotify portrait when the
/// server has a confident match, else the cover of a song of theirs.
struct TopArtistCard: View {
    @Environment(ServerSettings.self) private var settings
    let artist: TopArtist
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        NavigationLink(value: artist.id.map(BrowseRoute.artist) ?? .search(artist.name)) {
            CardTile(artwork: artist.coverTrackID.flatMap { settings.api.artworkURL(for: $0, size: ArtworkSize.card) },
                     identity: .artist(artist.name),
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
                     title: track.title, subtitle: track.artist, provenance: $artworkMatch)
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
