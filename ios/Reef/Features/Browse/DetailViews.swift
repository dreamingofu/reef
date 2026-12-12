import SwiftUI

struct AlbumView: View {
    @Environment(ServerSettings.self) private var settings
    @State private var model = PageModel<AlbumPage>()
    let id: String

    var body: some View {
        PageStateView(state: model.state(for: .init(server: settings.address, id: id)),
                      failureTitle: "Album Didn't Load", retry: retry) { album in
            List {
                PageHeader(artwork: album.thumb, identity: .album(title: album.title, artist: album.artist),
                           title: album.title, subtitle: credit(album), credits: album.artists,
                           detail: album.year, tracks: album.tracks)
                if album.blocked {
                    Label("You've hidden this artist.", systemImage: "eye.slash")
                        .foregroundStyle(.secondary)
                        .reefRow()
                }
                Section(heading: "Songs") {
                    ForEach(album.tracks.indices, id: \.self) { index in
                        TrackRow(queue: album.tracks, index: index, number: index + 1)
                    }
                }
                .reefRow()
            }
            .reefList()
            .refreshable(action: reload)
        }
        .navigationTitle("Album")
        .navigationBarTitleDisplayMode(.inline)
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
            List {
                PageHeader(artwork: artist.thumb, identity: .artist(artist.name), artist: .page(artist),
                           title: artist.name, detail: artist.description, isCircle: true, tracks: artist.songs)
                if artist.blocked {
                    Label("You've hidden this artist.", systemImage: "eye.slash")
                        .foregroundStyle(.secondary)
                        .reefRow()
                }
                if !artist.songs.isEmpty {
                    Section {
                        ForEach(artist.songs.indices, id: \.self) { index in
                            TrackRow(queue: artist.songs, index: index)
                        }
                    } header: {
                        topSongsHeading(artist.songsPlaylistID)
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
                cardShelf("Fans Also Like", artist.related.map(\.card))
            }
            .reefList()
            .refreshable(action: reload)
        }
        .navigationTitle("Artist")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: settings.address, reload)
    }

    /// "Top Songs", and beside it the way to all of them, so the releases follow straight after the songs.
    private func topSongsHeading(_ list: String?) -> some View {
        HStack {
            ListHeading("Top Songs")
            Spacer(minLength: ReefTheme.Gap.sm)
            if let list {
                Button("All Songs") {
                    openRoute(.remotePlaylist(list))
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ReefTheme.accent)
                .frame(minHeight: ReefTheme.minTap)
                .contentShape(Rectangle())
                .textCase(nil)
                .padding(.vertical, -ReefTheme.Gap.sm)
                .accessibilityHint("Opens every song by this artist")
            }
        }
        .listRowInsets(.vertical, ReefTheme.Gap.xs)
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

struct RemotePlaylistView: View {
    @Environment(ServerSettings.self) private var settings
    @State private var model = PageModel<RemotePlaylistPage>()
    let id: String

    var body: some View {
        PageStateView(state: model.state(for: .init(server: settings.address, id: id)),
                      failureTitle: "Playlist Didn't Load", retry: retry) { page in
            List {
                PageHeader(artwork: page.thumb, title: page.title ?? "Mix", subtitle: page.author,
                           detail: PageHeader.songs(page.tracks.count, page.description),
                           tracks: page.tracks, downloadKey: "public:\(id)")
                Section(heading: "Songs") {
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
            .reefList()
            .refreshable(action: reload)
        }
        .navigationTitle("Playlist")
        .navigationBarTitleDisplayMode(.inline)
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
