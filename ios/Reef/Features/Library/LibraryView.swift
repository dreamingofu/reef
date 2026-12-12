import SwiftUI

/// The listener's library on this server: a filter field, category chips, then liked and kept songs, playlists, the
/// artists on those songs and the server library's newest albums, as a cover grid or rows.
struct LibraryView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistStore.self) private var playlists
    @Environment(KeepJobsModel.self) private var jobs
    @Environment(\.openRoute) private var openRoute
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var isNaming = false
    @State private var newName = ""
    @State private var category = LibraryCategory.all
    @State private var query = ""
    @SceneStorage("library.sort") private var sort = LibrarySort.original
    @SceneStorage("library.layout") private var layout = LibraryLayout.grid

    var body: some View {
        let content = LibraryContent(playlists: playlists.summaries(on: settings.address),
                                     liked: library.liked(on: settings.address),
                                     kept: library.kept(on: settings.address),
                                     albums: library.recentAlbums(on: settings.address),
                                     query: query, sort: sort)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: ReefTheme.Gap.xl) {
                VStack(alignment: .leading, spacing: ReefTheme.Gap.sm) {
                    SearchPillField(prompt: "Search your library", text: $query, identifier: "library.search")
                    chips
                }
                sections(content)
            }
            .padding(.horizontal)
            .padding(.vertical, ReefTheme.Gap.sm)
        }
        .scrollDismissesKeyboard(.immediately)
        .reefCanvas()
        .navigationTitle("Library")
        .toolbarTitleDisplayMode(.inlineLarge)
        .refreshable(action: reload)
        .task(id: settings.address, reload)
        .alert("New Playlist", isPresented: $isNaming) {
            TextField("Name", text: $newName, prompt: .reefPrompt("Name"))
                .accessibilityIdentifier("playlist.nameField")
            Button("Cancel", role: .cancel) {}
            Button("Create", action: create)
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    /// Grid or rows: always rows at accessibility text sizes, where two covers side by side can't hold their titles.
    private var effectiveLayout: LibraryLayout {
        typeSize.isAccessibilitySize ? .list : layout
    }

    /// A sideways row of chips; stacked at accessibility text sizes, so none is ever off to the side.
    @ViewBuilder
    private var chips: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 0) {
                chipButtons
            }
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: ReefTheme.Gap.sm) {
                    chipButtons
                }
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
        }
    }

    /// Names only: how many there are is on the tiles and on the picked category's own line.
    private var chipButtons: some View {
        ForEach(LibraryCategory.allCases, id: \.self) { item in
            ChipButton(title: item.title, isSelected: category == item) {
                category = item
            }
            .accessibilityIdentifier("library.category.\(item.rawValue)")
        }
    }

    /// One category's line: how much of it there is, then how it's shown.
    private func controls(_ content: LibraryContent) -> some View {
        HStack(spacing: 0) {
            Text(content.summary(for: category))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("library.summary")
            Spacer(minLength: ReefTheme.Gap.sm)
            if category == .playlists, !content.isSearching {
                newPlaylistButton
            }
            viewOptions
        }
        .padding(.vertical, -ReefTheme.Gap.sm)
    }

    /// The order and the layout, in one menu that checks what is on. Its icon is red while the order isn't the
    /// server's own. No layout to pick at accessibility text sizes (always rows).
    private var viewOptions: some View {
        Menu {
            Section("Sort by") {
                Picker("Sort by", selection: $sort) {
                    ForEach(LibrarySort.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
            }
            if !typeSize.isAccessibilitySize {
                Section("Show as") {
                    Picker("Show as", selection: $layout) {
                        ForEach(LibraryLayout.allCases, id: \.self) { option in
                            Label(option.title, systemImage: option.systemImage).tag(option)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(sort == .original ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(ReefTheme.accent))
                Text("View options")
                    .foregroundStyle(Color.secondary)
            }
            .font(.subheadline.weight(.medium))
            .frame(minHeight: ReefTheme.minTap)
            .contentShape(Rectangle())
        }
        .pickerStyle(.inline)
        .menuOrder(.fixed)
        .accessibilityLabel("View options")
        .accessibilityValue("\(sort.title), \(effectiveLayout.title)")
        .accessibilityIdentifier("library.viewOptions")
    }

    @ViewBuilder
    private func sections(_ content: LibraryContent) -> some View {
        if category == .all {
            if !content.isSearching {
                collections(content)
                KeepJobsCard()
            }
            playlistsSection(content)
            if content.isSearching {
                songsSection(content)
                artistsSection(content)
            }
            albumsSection(content, asShelf: !content.isSearching)
        } else {
            VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                controls(content)
                switch category {
                case .all: EmptyView()
                case .playlists: playlistsSection(content)
                case .songs: songsSection(content)
                case .artists: artistsSection(content)
                case .albums: albumsSection(content, asShelf: false)
                }
            }
        }
    }

    // MARK: - Collections

    /// Liked and Kept, the two song lists, side by side.
    private func collections(_ content: LibraryContent) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: ReefTheme.Gap.sm))
            : AnyLayout(HStackLayout(spacing: ReefTheme.Gap.sm))
        return layout {
            NavigationLink(value: BrowseRoute.liked) {
                CollectionTile(title: "Liked Songs", systemImage: "heart.fill",
                               caption: LibraryContent.collectionCaption(content.liked))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("library.liked")
            NavigationLink(value: BrowseRoute.kept) {
                CollectionTile(title: "Kept Songs", systemImage: "arrow.down.circle.fill",
                               caption: LibraryContent.collectionCaption(content.kept))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("library.kept")
        }
    }

    // MARK: - Playlists

    @ViewBuilder
    private func playlistsSection(_ content: LibraryContent) -> some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            if category == .all {
                SectionTitle(title: "Playlists") {
                    HStack(spacing: 0) {
                        if !content.isSearching {
                            newPlaylistButton
                        }
                        viewOptions
                    }
                    // The 44 pt targets reach into the space around the heading.
                    .padding(.vertical, -ReefTheme.Gap.sm)
                }
            }
            switch content.playlists {
            case .idle, .loading:
                ProgressView()
                    .frame(maxWidth: .infinity)
            case .failed(let message):
                LoadFailedRow(message: message, retry: retry)
            case .loaded:
                let rows = content.filteredPlaylists
                if effectiveLayout == .grid {
                    LazyVGrid(columns: gridColumns, alignment: .leading, spacing: ReefTheme.Gap.lg) {
                        ForEach(rows) { row in
                            NavigationLink(value: BrowseRoute.localPlaylist(row.id)) {
                                PlaylistTile(summary: row)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("playlist.\(row.id)")
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            NavigationLink(value: BrowseRoute.localPlaylist(row.id)) {
                                PlaylistRowLabel(summary: row)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, ReefTheme.Gap.sm)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("playlist.\(row.id)")
                        }
                    }
                }
                if rows.isEmpty {
                    Text(content.isSearching ? "No playlists match “\(content.query)”."
                                             : "No playlists yet. Make one with the plus button.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var newPlaylistButton: some View {
        Button("New Playlist", systemImage: "plus") {
            newName = ""
            isNaming = true
        }
        .labelStyle(.iconOnly)
        .font(.title3.weight(.semibold))
        .foregroundStyle(ReefTheme.accent)
        .buttonStyle(.reefIcon)
        .disabled(playlists.isCreating)
        .accessibilityIdentifier("library.newPlaylist")
    }

    // MARK: - Songs

    /// Liked and kept songs together, each once, as one dense cover grid (or rows). Liked Songs and Kept Songs keep
    /// their own pages, with Play and Shuffle, under All.
    @ViewBuilder
    private func songsSection(_ content: LibraryContent) -> some View {
        let tracks = content.filteredSongs
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            if content.isSearching, category == .all {
                SectionTitle("Songs")
            }
            if let message = content.songsFailure {
                LoadFailedRow(message: message, retry: retry)
            }
            if tracks.isEmpty, content.songsPending {
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else if tracks.isEmpty {
                if content.songsFailure == nil {
                    Text(content.isSearching ? "No songs match “\(content.query)”."
                                             : "Like or keep a song from its menu and it shows up here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if effectiveLayout == .grid {
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: ReefTheme.Gap.lg) {
                    ForEach(tracks.indices, id: \.self) { index in
                        TrackTile(queue: tracks, index: index)
                    }
                }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(tracks.indices, id: \.self) { index in
                        TrackRow(queue: tracks, index: index)
                            .padding(.vertical, ReefTheme.Gap.xs)
                    }
                }
            }
        }
    }

    // MARK: - Artists

    @ViewBuilder
    private func artistsSection(_ content: LibraryContent) -> some View {
        let artists = content.filteredArtists
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            if category == .all {
                SectionTitle("Artists")
            }
            // A failed list says so (with Retry) and the other list's artists still show.
            if let message = content.songsFailure {
                LoadFailedRow(message: message, retry: retry)
            }
            if artists.isEmpty, content.songsPending {
                ProgressView()
                    .frame(maxWidth: .infinity)
            } else if artists.isEmpty {
                if content.songsFailure == nil {
                    Text(content.isSearching ? "No artists match “\(content.query)”."
                                             : "Artists from your liked and kept songs show here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if effectiveLayout == .grid {
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: ReefTheme.Gap.lg) {
                    ForEach(artists) { artist in
                        LibraryArtistLink(artist: artist, artwork: artwork(artist), asTile: true)
                    }
                }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(artists) { artist in
                        LibraryArtistLink(artist: artist, artwork: artwork(artist), asTile: false)
                    }
                }
            }
        }
    }

    private func artwork(_ artist: LibraryArtist) -> URL? {
        settings.api.artworkURL(for: artist.coverTrackID, size: ArtworkSize.card)
    }

    // MARK: - Albums

    /// Navidrome's newest albums. Reef has no page for library albums, so they're shown, not opened.
    @ViewBuilder
    private func albumsSection(_ content: LibraryContent, asShelf: Bool) -> some View {
        let albums = content.filteredAlbums
        switch content.albums {
        case .idle, .loading:
            if !asShelf {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                SectionTitle("Recently Added")
                LoadFailedRow(message: message) {
                    let api = settings.api
                    Task { await library.loadRecentAlbums(using: api) }
                }
            }
        case .loaded where albums.isEmpty:
            if !asShelf {
                Text(content.isSearching ? "No albums match “\(content.query)”."
                                         : "Albums added to the server's library show here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        case .loaded:
            if asShelf {
                ShelfSection(title: "Recently Added", subtitle: "New in your library") {
                    ForEach(albums) { album in
                        albumTile(album)
                    }
                }
                .padding(.horizontal, -16)
            } else {
                VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                    if category == .all {
                        SectionTitle("Recently Added")
                    }
                    if effectiveLayout == .grid {
                        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: ReefTheme.Gap.lg) {
                            ForEach(albums) { album in
                                albumTile(album, fillsWidth: true)
                            }
                        }
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(albums) { album in
                                AlbumRowLabel(artwork: cover(album), album: album)
                            }
                        }
                    }
                }
            }
        }
    }

    private func albumTile(_ album: RecentAlbum, fillsWidth: Bool = false) -> some View {
        LibraryAlbumTile(album: album, artwork: cover(album), fillsWidth: fillsWidth)
    }

    private func cover(_ album: RecentAlbum) -> URL? {
        album.cover.map { settings.api.coverURL(for: $0, size: ArtworkSize.card) }
    }

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 100), spacing: ReefTheme.Gap.md, alignment: .top)]
    }

    // MARK: - Loading

    private func reload() async {
        let api = settings.api
        async let lists: Void = playlists.loadList(using: api)
        async let songs: Void = library.load(using: api)
        async let albums: Void = library.loadRecentAlbums(using: api)
        async let keeps: Void = jobs.refresh(using: api)
        _ = await (lists, songs, albums, keeps)
    }

    private func retry() {
        Task { await reload() }
    }

    private func create() {
        let api = settings.api
        let name = newName
        Task {
            if let created = await playlists.create(named: name, using: api) {
                openRoute(.localPlaylist(created.id))
            }
        }
    }
}

/// The Library's chips.
enum LibraryCategory: String, CaseIterable {
    case all, playlists, songs, artists, albums

    var title: String {
        switch self {
        case .all: "All"
        case .playlists: "Playlists"
        case .songs: "Songs"
        case .artists: "Artists"
        case .albums: "Albums"
        }
    }
}

/// The server's order, or by name.
enum LibrarySort: String, CaseIterable {
    case original, name

    var title: String {
        switch self {
        case .original: "Default Order"
        case .name: "Name"
        }
    }
}

enum LibraryLayout: String, CaseIterable {
    case grid, list

    var title: String {
        switch self {
        case .grid: "Grid"
        case .list: "List"
        }
    }

    var systemImage: String {
        switch self {
        case .grid: "square.grid.2x2"
        case .list: "list.bullet"
        }
    }
}

/// What the Library shows for one search text and sort, from the stores' current lists.
struct LibraryContent {
    let playlists: LoadState<[PlaylistSummary]>
    let liked: LoadState<[Track]>
    let kept: LoadState<[Track]>
    let albums: LoadState<[RecentAlbum]>
    let query: String
    let sort: LibrarySort

    init(playlists: LoadState<[PlaylistSummary]>, liked: LoadState<[Track]>, kept: LoadState<[Track]>,
         albums: LoadState<[RecentAlbum]>, query: String, sort: LibrarySort) {
        self.playlists = playlists
        self.liked = liked
        self.kept = kept
        self.albums = albums
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sort = sort
    }

    var isSearching: Bool { !query.isEmpty }

    var filteredPlaylists: [PlaylistSummary] {
        sorted((playlists.value ?? []).filter { matches($0.name) }, by: \.name)
    }

    /// Liked then kept songs, each once, filtered and sorted.
    var filteredSongs: [Track] {
        var seen = Set<String>()
        let all = ((liked.value ?? []) + (kept.value ?? [])).filter { seen.insert($0.id).inserted }
        return sorted(all.filter { matches($0.title, $0.artist, $0.album ?? "") }, by: \.title)
    }

    /// The liked or kept list is still on its way.
    var songsPending: Bool {
        Self.isPending(liked) || Self.isPending(kept)
    }

    /// Why the liked or kept list didn't load, if either didn't.
    var songsFailure: String? {
        if case .failed(let message) = liked { return message }
        if case .failed(let message) = kept { return message }
        return nil
    }

    var filteredArtists: [LibraryArtist] {
        let all = LibraryArtist.collect(from: (liked.value ?? []) + (kept.value ?? [])).filter { matches($0.name) }
        return sorted(all, by: \.name)
    }

    var filteredAlbums: [RecentAlbum] {
        sorted((albums.value ?? []).filter { matches($0.name, $0.artist) }, by: \.name)
    }

    /// How many of a category are shown; nil until its lists have answered (or when none loaded).
    func count(of category: LibraryCategory) -> Int? {
        switch category {
        case .all: nil
        case .playlists: playlists.value.map { _ in filteredPlaylists.count }
        case .songs: liked.value == nil && kept.value == nil ? nil : filteredSongs.count
        case .artists: liked.value == nil && kept.value == nil ? nil : filteredArtists.count
        case .albums: albums.value.map { _ in filteredAlbums.count }
        }
    }

    func summary(for category: LibraryCategory) -> String {
        func counted(_ count: Int?, _ one: String, _ many: String) -> String? {
            count.map { $0 == 1 ? "1 \(one)" : "\($0) \(many)" }
        }
        let playlists = counted(count(of: .playlists), "playlist", "playlists")
        let songs = counted(count(of: .songs), "song", "songs")
        let songsUnknown = songsPending ? "Loading" : "Songs didn't load"
        switch category {
        case .all: return [playlists, songs].compactMap { $0 }.joined(separator: " · ")
        case .playlists: return playlists ?? (Self.isPending(self.playlists) ? "Loading" : "Playlists didn't load")
        case .songs: return songs ?? songsUnknown
        case .artists: return counted(count(of: .artists), "artist", "artists") ?? songsUnknown
        case .albums:
            return counted(count(of: .albums), "recent album", "recent albums")
                ?? (Self.isPending(albums) ? "Loading" : "Albums didn't load")
        }
    }

    /// What the Liked or Kept tile says under its title: its size once loaded, else whether it is on its way.
    static func collectionCaption(_ state: LoadState<[Track]>) -> String {
        if let tracks = state.value { return tracks.count == 1 ? "1 song" : "\(tracks.count) songs" }
        return isPending(state) ? "Loading" : "Couldn't load"
    }

    private static func isPending<Value>(_ state: LoadState<Value>) -> Bool {
        switch state {
        case .idle, .loading: true
        case .loaded, .failed: false
        }
    }

    private func matches(_ fields: String...) -> Bool {
        query.isEmpty || fields.contains { $0.localizedStandardContains(query) }
    }

    private func sorted<Item>(_ items: [Item], by name: KeyPath<Item, String>) -> [Item] {
        switch sort {
        case .original: items
        case .name: items.sorted { $0[keyPath: name].localizedStandardCompare($1[keyPath: name]) == .orderedAscending }
        }
    }
}

/// An artist named on the listener's liked and kept songs. Its page when the server gave its id, else a search
/// for its name.
struct LibraryArtist: Identifiable, Hashable {
    /// The artist's page id when known, else its name: unique in a `collect` result.
    let id: String
    let name: String
    let artistID: String?
    let songs: Int
    /// A song of theirs, for the art.
    let coverTrackID: String

    var route: BrowseRoute {
        artistID.map(BrowseRoute.artist) ?? .search(name)
    }

    var songsText: String {
        songs == 1 ? "1 song" : "\(songs) songs"
    }

    /// One entry per artist, in the order they first appear; each song counts once per artist. Credits with the same
    /// page id are one artist whatever they are called (the first name shown wins); a credit without an id joins the
    /// artist of the same name (case-insensitive).
    static func collect(from tracks: [Track]) -> [LibraryArtist] {
        struct Entry {
            var name: String
            var artistID: String?
            var songs: Set<String>
            var cover: String
        }
        var entries: [Entry] = []
        var byID: [String: Int] = [:]
        var byName: [String: Int] = [:]
        for track in tracks where !track.isPlaceholder {
            let credits = track.artists.isEmpty
                ? (track.artist.isEmpty ? [] : [ArtistCredit(name: track.artist)])
                : track.artists
            for credit in credits where !credit.name.isEmpty {
                let name = credit.name.lowercased()
                let index: Int
                if let id = credit.id, let known = byID[id] {
                    index = known
                } else if let known = byName[name], credit.id == nil || entries[known].artistID == nil {
                    // The same name: the artist without an id learns this one's.
                    index = known
                    if let id = credit.id {
                        entries[known].artistID = id
                        byID[id] = known
                    }
                } else {
                    index = entries.count
                    entries.append(Entry(name: credit.name, artistID: credit.id, songs: [], cover: track.id))
                    if let id = credit.id {
                        byID[id] = index
                    }
                }
                if byName[name] == nil {
                    byName[name] = index
                }
                entries[index].songs.insert(track.id)
            }
        }
        return entries.map { entry in
            LibraryArtist(id: entry.artistID.map { "id:\($0)" } ?? "name:\(entry.name.lowercased())",
                          name: entry.name, artistID: entry.artistID, songs: entry.songs.count,
                          coverTrackID: entry.cover)
        }
    }
}

/// Liked or Kept: its mark, its name and its count on a matte surface.
private struct CollectionTile: View {
    let title: String
    let systemImage: String
    let caption: String
    @ScaledMetric(relativeTo: .title2) private var iconWidth: CGFloat = 28

    var body: some View {
        HStack(spacing: ReefTheme.Gap.sm) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(ReefTheme.accent)
                .frame(width: iconWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(caption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(ReefTheme.Gap.md)
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: .infinity)
        .reefSurface(radius: ReefTheme.Radius.control)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A local playlist as a cover over its name and size.
private struct PlaylistTile: View {
    @Environment(ServerSettings.self) private var settings
    let summary: PlaylistSummary

    var body: some View {
        CardTile(artwork: summary.coverTrackID.flatMap { settings.api.artworkURL(for: $0, size: ArtworkSize.card) },
                 title: summary.name,
                 subtitle: summary.count == 1 ? "1 song" : "\(summary.count) songs", fillsWidth: true)
    }
}

/// A song as a cover that plays the list from it, its menu on the cover's corner, and a small title and artist under
/// it. The song that plays carries a speaker mark and a red title.
///
/// Spotify art carries nothing on it: while it shows, the speaker mark moves beside the title and the menu moves
/// there too (same 44 pt button), and the artist line carries the Spotify mark.
struct TrackTile: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    let queue: [Track]
    let index: Int
    @State private var artworkMatch: SpotifyArtworkMatch?

    private var track: Track { queue[index] }
    private var isCurrent: Bool { playback.currentTrack?.id == track.id }

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
            Button {
                playback.play(queue, startingAt: index)
            } label: {
                ArtworkView(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.card), identity: .track(track),
                            cornerRadius: ReefTheme.Radius.cover, provenance: $artworkMatch) {
                    queue.following(index).map { track in
                        ArtworkPreload(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.card),
                                       identity: .track(track))
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if artworkMatch == nil, isCurrent {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(ReefTheme.accent, in: Circle())
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(track.title), \(track.artist)")
            .accessibilityHint(track.isPlaceholder ? "Finds this song, then plays it" : "Plays this song")
            .accessibilityIdentifier("track.\(track.id)")
            .spotifyArtworkAccessibility(artworkMatch)
            .overlay(alignment: .topTrailing) {
                if artworkMatch == nil {
                    TrackMenu(track: track)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.white)
                        .background(alignment: .center) {
                            Circle()
                                .fill(.black.opacity(0.55))
                                .frame(width: 26, height: 26)
                        }
                }
            }
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if artworkMatch != nil, isCurrent {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(ReefTheme.accent)
                        }
                        Text(track.title.isEmpty ? "Untitled" : track.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isCurrent ? AnyShapeStyle(ReefTheme.accent)
                                             : track.isPlaceholder ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                            .lineLimit(1)
                    }
                    HStack(spacing: 4) {
                        if artworkMatch != nil {
                            SpotifyGlyph()
                        }
                        Text(track.isPlaceholder ? "Matched when played" : track.artist)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .accessibilityHidden(true)
                if artworkMatch != nil {
                    Spacer(minLength: 0)
                    TrackMenu(track: track, artworkMatch: artworkMatch)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .contextMenu {
            TrackActions(track: track)
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }
}

/// A library artist as a grid tile or a list row that opens its page; the photo kept for that page, else its Spotify
/// portrait when matched.
private struct LibraryArtistLink: View {
    let artist: LibraryArtist
    let artwork: URL?
    let asTile: Bool
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        NavigationLink(value: artist.route) {
            if asTile {
                CardTile(artwork: artwork, identity: .artist(artist.name), artist: .tile(artist.artistID),
                         title: artist.name,
                         subtitle: artist.songsText, isCircle: true, fillsWidth: true, provenance: $artworkMatch)
            } else {
                ArtistRowLabel(artwork: artwork, artist: artist, artworkMatch: $artworkMatch)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.artist.\(artist.id)")
        .contextMenu {
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }
}

/// A library album as a card; its Spotify cover when matched. Shown, not opened (Reef has no library album page).
private struct LibraryAlbumTile: View {
    let album: RecentAlbum
    let artwork: URL?
    let fillsWidth: Bool
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        CardTile(artwork: artwork, identity: .album(title: album.name, artist: album.artist), title: album.name,
                 subtitle: album.detail, fillsWidth: fillsWidth, provenance: $artworkMatch)
            .contextMenu {
                SpotifyArtworkMenuSection(match: artworkMatch)
            }
    }
}

private struct ArtistRowLabel: View {
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 52
    let artwork: URL?
    let artist: LibraryArtist
    @Binding var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        HStack(spacing: ReefTheme.Gap.md) {
            ArtworkView(url: artwork, identity: .artist(artist.name), artist: .tile(artist.artistID), isCircle: true,
                        provenance: $artworkMatch)
                .frame(width: artSide, height: artSide)
            VStack(alignment: .leading, spacing: 2) {
                Text(artist.name)
                    .foregroundStyle(.primary)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if artworkMatch != nil {
                        SpotifyGlyph()
                    }
                    Text(artist.songsText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, ReefTheme.Gap.sm)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .spotifyArtworkAccessibility(artworkMatch)
    }
}

private struct AlbumRowLabel: View {
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 52
    let artwork: URL?
    let album: RecentAlbum
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        HStack(spacing: ReefTheme.Gap.md) {
            ArtworkView(url: artwork, identity: .album(title: album.name, artist: album.artist),
                        provenance: $artworkMatch)
                .frame(width: artSide, height: artSide)
            VStack(alignment: .leading, spacing: 2) {
                Text(album.name)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if artworkMatch != nil {
                        SpotifyGlyph()
                    }
                    Text(album.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, ReefTheme.Gap.sm)
        .accessibilityElement(children: .combine)
        .spotifyArtworkAccessibility(artworkMatch)
        .contextMenu {
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }
}

extension RecentAlbum {
    /// Artist and year.
    var detail: String {
        [artist, year.map(String.init)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Play and Shuffle for a list of songs, sharing the row: red and matte. Stacked when large text needs the width.
struct PlayShuffleButtons: View {
    @Environment(PlaybackController.self) private var playback
    let tracks: [Track]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: ReefTheme.Gap.sm) { buttons }
            VStack(spacing: ReefTheme.Gap.sm) { buttons }
        }
        .disabled(tracks.isEmpty)
    }

    @ViewBuilder
    private var buttons: some View {
        Button {
            playback.play(tracks, startingAt: 0)
        } label: {
            Label("Play", systemImage: "play.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.reefProminent)
        .accessibilityIdentifier("page.play")
        Button {
            guard let start = tracks.indices.randomElement() else { return }
            playback.setShuffle(true)
            playback.play(tracks, startingAt: start)
        } label: {
            Label("Shuffle", systemImage: "shuffle")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.reefQuiet)
        .accessibilityIdentifier("page.shuffle")
    }
}

struct PlaylistRowLabel: View {
    @Environment(ServerSettings.self) private var settings
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 52
    let summary: PlaylistSummary

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(url: summary.coverTrackID.flatMap { settings.api.artworkURL(for: $0, size: ArtworkSize.row) })
                .frame(width: artSide, height: artSide)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.name)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(summary.count == 1 ? "1 song" : "\(summary.count) songs")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Kept tracks (`/api/history`).
struct KeptSongsView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library

    var body: some View {
        SongListView(state: library.kept(on: settings.address), title: "Kept Songs",
                     emptyTitle: "Nothing Kept Yet",
                     emptyText: "Download a song to Android from its row or menu to keep it on your server.",
                     deletesKept: true, reload: reload)
    }

    private func reload() async {
        await library.load(using: settings.api)
    }
}

/// Liked tracks (`/api/likes`).
struct LikedSongsView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library

    var body: some View {
        SongListView(state: library.liked(on: settings.address), title: "Liked Songs",
                     emptyTitle: "No Liked Songs", emptyText: "Like a song from its menu and it shows up here.",
                     reload: reload)
    }

    private func reload() async {
        await library.load(using: settings.api)
    }
}

private struct SongListView: View {
    @Environment(ServerSettings.self) private var settings
    let state: LoadState<[Track]>
    let title: String
    let emptyTitle: String
    let emptyText: String
    /// The kept list: each row can be deleted from Android (a swipe, or its menu).
    var deletesKept = false
    let reload: () async -> Void
    @Environment(\.deleteKept) private var deleteKept
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Group {
            switch state {
            case .idle, .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                LoadFailedView(title: "\(title) Didn't Load", message: message) {
                    Task { await reload() }
                }
            case .loaded(let tracks) where tracks.isEmpty:
                ContentUnavailableView(emptyTitle, systemImage: "music.note", description: Text(emptyText))
                    .statePage()
            case .loaded(let tracks):
                List {
                    PlayShuffleButtons(tracks: tracks)
                        .buttonStyle(.borderless)
                        .listRowSeparator(.hidden)
                        .reefRow()
                    Section(heading: tracks.count == 1 ? "1 song" : "\(tracks.count) songs") {
                        ForEach(tracks.indices, id: \.self) { index in
                            TrackRow(queue: tracks, index: index)
                                .reefRow()
                                .swipeActions {
                                    if deletesKept, tracks[index].sourceKey != "nd" {
                                        Button("Delete from Android", systemImage: "trash", role: .destructive) {
                                            deleteKept(tracks[index])
                                        }
                                        .disabled(library.pendingDelete != nil)
                                    }
                                }
                        }
                    }
                }
            }
        }
        .reefList()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reload() }
        .task(id: settings.address) { await reload() }
    }
}
