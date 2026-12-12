import SwiftUI

struct AlbumView: View {
    @Environment(ServerSettings.self) private var settings
    @State private var model = PageModel<AlbumPage>()
    @State private var tint: ArtworkTint?
    let id: String

    var body: some View {
        PageStateView(state: model.state(for: .init(server: settings.address, id: id)),
                      failureTitle: "Album Didn't Load", retry: retry) { album in
            TintedPage(title: album.title, tint: tint) {
                PageHeader(art: .cover(album.thumb, identity: .album(title: album.title, artist: album.artist)),
                           isCentered: true, title: album.title, subtitle: credit(album), credits: album.artists,
                           detail: ["Album", album.year].compactMap { $0 }.joined(separator: " · "),
                           tracks: album.tracks, tint: $tint) {
                    PageMenu { PageSongActions(tracks: album.tracks) }
                }
            } rows: {
                if album.blocked {
                    Label("You've hidden this artist.", systemImage: "eye.slash")
                        .foregroundStyle(.secondary)
                        .reefRow()
                }
                ForEach(album.tracks.indices, id: \.self) { index in
                    TrackRow(queue: album.tracks, index: index, number: index + 1)
                }
                .reefRow()
            }
            .refreshable(action: reload)
        }
        .task(id: settings.address, reload)
    }

    /// The album's artist line, else the names of its credits (a partial answer can leave the line out, not the
    /// links).
    private func credit(_ album: AlbumPage) -> String {
        album.artist.isEmpty ? album.artists.map(\.name).joined(separator: ", ") : album.artist
    }

    private func reload() async {
        await model.load(id, using: settings.api) { [id] api in try await api.album(id) }
    }

    private func retry() {
        Task { await reload() }
    }
}

struct ArtistView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(\.openRoute) private var openRoute
    @State private var model = PageModel<ArtistPage>()
    let id: String

    var body: some View {
        PageStateView(state: model.state(for: .init(server: settings.address, id: id)),
                      failureTitle: "Artist Didn't Load", retry: retry) { artist in
            TintedPage(title: artist.name, tint: nil, bleedsToTop: true) {
                ArtistHeader(artist: artist)
            } rows: {
                if artist.blocked {
                    Label("You've hidden this artist.", systemImage: "eye.slash")
                        .foregroundStyle(.secondary)
                        .reefRow()
                }
                if !artist.songs.isEmpty {
                    Section(heading: "Popular") {
                        ForEach(artist.songs.indices, id: \.self) { index in
                            TrackRow(queue: artist.songs, index: index, rank: index + 1)
                        }
                        if let list = artist.songsPlaylistID {
                            Button("See all songs") {
                                openRoute(.remotePlaylist(list))
                            }
                            .buttonStyle(OutlinePillButtonStyle())
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("artist.allSongs")
                        }
                    }
                    .reefRow()
                }
                cardShelf("Albums", artist.albums.map(\.card), by: artist.name)
                cardShelf("Singles & EPs", artist.singles.map(\.card), by: artist.name)
                if !artist.videos.isEmpty {
                    Section(heading: "Videos") {
                        ForEach(artist.videos.indices, id: \.self) { index in
                            TrackRow(queue: artist.videos, index: index)
                        }
                    }
                    .reefRow()
                }
                cardShelf("Fans also like", artist.related.map(\.card))
            }
            .refreshable(action: reload)
        }
        .task(id: settings.address, reload)
    }

    @ViewBuilder
    /// `artist`: who the shelf's releases are by (their cards only say type and year).
    private func cardShelf(_ title: String, _ cards: [BrowseCard], by artist: String? = nil) -> some View {
        if !cards.isEmpty {
            Section {
                ShelfSection(title: title) {
                    ForEach(cards) { card in
                        BrowseCardLink(card: card, artist: artist, shelf: cards)
                    }
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
            }
            .listRowSeparator(.hidden)
            .reefRow()
        }
    }

    private func reload() async {
        await model.load(id, using: settings.api) { [id] api in try await api.artist(id) }
    }

    private func retry() {
        Task { await reload() }
    }
}

/// The portrait across the whole width from the top of the screen, the name large over its darkened foot, then who they
/// are and what their songs can do.
private struct ArtistHeader: View {
    let artist: ArtistPage
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var nameSize: CGFloat = 46
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.sm) {
            ZStack(alignment: .bottomLeading) {
                ArtworkView(url: artist.thumb, identity: .artist(artist.name), artist: .page(artist), cornerRadius: 0,
                            provenance: $artworkMatch)
                    .aspectRatio(contentMode: .fill)
                    .containerRelativeFrame(.horizontal)
                    .frame(height: 350, alignment: .top)
                    .clipped()
                LinearGradient(stops: [.init(color: .black.opacity(0.25), location: 0),
                                       .init(color: .clear, location: 0.3),
                                       .init(color: .black.opacity(0.1), location: 0.5),
                                       .init(color: .black.opacity(0.75), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                Text(artist.name)
                    .font(.system(size: nameSize, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal)
                    .padding(.bottom, ReefTheme.Gap.sm)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("page.title")
            }
            .frame(height: 350)
            VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
                if let artworkMatch {
                    SpotifyArtworkLink(match: artworkMatch)
                        .padding(.vertical, -ReefTheme.Gap.sm)
                }
                if let description = artist.description, !description.isEmpty {
                    Text(description)
                        .font(.footnote)
                        .foregroundStyle(ReefTheme.muted)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                }
                PageActions(tracks: artist.songs) {
                    PageMenu { PageSongActions(tracks: artist.songs) }
                }
            }
            .padding(.horizontal)
        }
        .padding(.bottom, ReefTheme.Gap.sm)
        .background(ReefTheme.canvas)
    }
}

/// A small outlined pill, for a quiet way on at the end of a section.
struct OutlinePillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, ReefTheme.Gap.lg)
            .frame(minHeight: 32)
            .overlay(Capsule().strokeBorder(ReefTheme.chipEdge, lineWidth: 1))
            .frame(minHeight: ReefTheme.minTap)
            .contentShape(Rectangle())
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.6 : 1)
    }
}

struct RemotePlaylistView: View {
    @Environment(ServerSettings.self) private var settings
    @State private var model = PageModel<RemotePlaylistPage>()
    @State private var tint: ArtworkTint?
    let id: String

    var body: some View {
        PageStateView(state: model.state(for: .init(server: settings.address, id: id)),
                      failureTitle: "Playlist Didn't Load", retry: retry) { page in
            TintedPage(title: page.title ?? "Mix", tint: tint) {
                PageHeader(art: .cover(page.thumb), title: page.title ?? "Mix", subtitle: page.author,
                           detail: PageArt.songs(page.tracks.count, page.description), tracks: page.tracks,
                           downloadKey: "public:\(id)", tint: $tint) {
                    DownloadAllButton(tracks: page.tracks, key: "public:\(id)")
                    PageMenu { PageSongActions(tracks: page.tracks) }
                }
            } rows: {
                Group {
                    if page.tracks.isEmpty {
                        Text("This playlist is empty.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(page.tracks.indices, id: \.self) { index in
                        TrackRow(queue: page.tracks, index: index)
                    }
                }
                .reefRow()
            }
            .refreshable(action: reload)
        }
        .task(id: settings.address, reload)
    }

    private func reload() async {
        await model.load(id, using: settings.api) { [id] api in try await api.remotePlaylist(id) }
    }

    private func retry() {
        Task { await reload() }
    }
}

struct MoodView: View {
    @Environment(ServerSettings.self) private var settings
    @State private var model = PageModel<MoodPage>()
    let params: String
    let title: String

    var body: some View {
        PageStateView(state: model.state(for: .init(server: settings.address, id: params)),
                      failureTitle: "\(title) Didn't Load", retry: retry) { page in
            if page.playlists.isEmpty {
                ContentUnavailableView("No Playlists", systemImage: "music.note.list",
                                       description: Text("Playlists for \(title) aren't here yet. Try again in a minute."))
                    .statePage()
            } else {
                List(page.playlists) { card in
                    BrowseCardRow(card: card)
                        .reefRow()
                }
                .reefList()
                .refreshable(action: reload)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: settings.address, reload)
    }

    private func reload() async {
        await model.load(params, using: settings.api) { [params] api in try await api.mood(params) }
    }

    private func retry() {
        Task { await reload() }
    }
}

/// Songs for a fixed query from the server's default source.
struct QueryResultsView: View {
    @Environment(ServerSettings.self) private var settings
    @State private var model = PageModel<[Track]>()
    let query: String

    var body: some View {
        PageStateView(state: model.state(for: .init(server: settings.address, id: query)),
                      failureTitle: "Search Failed", retry: retry) { tracks in
            if tracks.isEmpty {
                ContentUnavailableView.search(text: query)
                    .statePage()
            } else {
                List(tracks.indices, id: \.self) { index in
                    TrackRow(queue: tracks, index: index)
                        .reefRow()
                }
                .reefList()
                .refreshable(action: reload)
            }
        }
        .navigationTitle(query)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: settings.address, reload)
    }

    private func reload() async {
        await model.load(query, using: settings.api) { [query] api in try await api.search(query) }
    }

    private func retry() {
        Task { await reload() }
    }
}
