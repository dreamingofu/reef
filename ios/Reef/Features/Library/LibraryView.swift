import SwiftUI

/// The listener's library on this server: liked and kept songs, playlists, the artists on those songs and the server
/// library's newest albums in one list (or a cover grid), narrowed by the chips and by Search in the header.
struct LibraryView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistStore.self) private var playlists
    @Environment(KeepJobsModel.self) private var jobs
    @Environment(\.createPlaylist) private var createPlaylist
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var category = LibraryCategory.all
    @State private var query = ""
    @State private var isSearching = false
    @SceneStorage("library.sort") private var sort = LibrarySort.original
    @SceneStorage("library.layout") private var layout = LibraryLayout.list

    var body: some View {
        let content = LibraryContent(playlists: playlists.summaries(on: settings.address),
                                     liked: library.liked(on: settings.address),
                                     kept: library.kept(on: settings.address),
                                     albums: library.recentAlbums(on: settings.address),
                                     query: query, sort: sort)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: ReefTheme.Gap.lg) {
                controls(content)
                if category == .all, !content.isSearching {
                    KeepJobsCard()
                }
                failures(content)
                items(content)
                if category == .songs || (category == .all && content.isSearching) {
                    songs(content)
                }
                if let words = emptyWords(content) {
                    Text(words)
                        .font(.subheadline)
                        .foregroundStyle(ReefTheme.muted)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, ReefTheme.Gap.lg)
        }
        .scrollDismissesKeyboard(.immediately)
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .reefCanvas()
        .navigationTitle("Your Library")
        .toolbarVisibility(.hidden, for: .navigationBar)
        .refreshable(action: reload)
        .task(id: settings.address, reload)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            RootHeader(title: "Your Library") {
                Button(isSearching ? "Close Search" : "Search Your Library", systemImage: isSearching ? "xmark" : "magnifyingglass") {
                    isSearching.toggle()
                    if !isSearching { query = "" }
                }
                .accessibilityIdentifier("library.searchToggle")
                Button("New Playlist", systemImage: "plus", action: createPlaylist)
                    .disabled(playlists.isCreating)
                    .accessibilityIdentifier("library.newPlaylist")
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            .foregroundStyle(.white)
            .buttonStyle(.reefIcon)
            .padding(.leading)
            .padding(.trailing, 6)
            if isSearching {
                SearchPillField(prompt: "Search your library", text: $query, identifier: "library.search",
                                takesFocus: true)
                    .padding(.horizontal)
                    .padding(.bottom, ReefTheme.Gap.xs)
            }
            chips
        }
        .background(ReefTheme.canvas)
    }

    /// The kinds, as a sideways row; the one picked is followed by a cross that shows everything again. Stacked at
    /// accessibility text sizes, so none is ever off to the side.
    @ViewBuilder
    private var chips: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 0) {
                chipButtons
            }
            .padding(.horizontal)
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: ReefTheme.Gap.sm) {
                    chipButtons
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder
    private var chipButtons: some View {
        if category != .all {
            Button("Show Everything", systemImage: "xmark") { category = .all }
                .labelStyle(.iconOnly)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(ReefTheme.surface, in: Circle())
                .overlay(Circle().strokeBorder(ReefTheme.chipEdge, lineWidth: 1))
                .buttonStyle(.reefIcon)
                .padding(.horizontal, -6)
                .accessibilityIdentifier("library.category.all")
        }
        ForEach(LibraryCategory.allCases.filter { $0 != .all }, id: \.self) { item in
            ChipButton(title: item.title, isSelected: category == item) {
                category = category == item ? .all : item
            }
            .accessibilityIdentifier("library.category.\(item.rawValue)")
        }
    }

    /// The order on the left; on the right how many there are of a kind, then list or grid.
    private func controls(_ content: LibraryContent) -> some View {
        HStack(spacing: 0) {
            Menu {
                Picker("Sort by", selection: $sort) {
                    ForEach(LibrarySort.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: ReefTheme.Gap.sm) {
                    Image(systemName: "arrow.up.arrow.down")
                    Text(sort.title)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .frame(minHeight: ReefTheme.minTap)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Sort by")
            .accessibilityValue(sort.title)
            .accessibilityIdentifier("library.sort")
            Spacer(minLength: ReefTheme.Gap.sm)
            if category != .all || content.isSearching {
                Text(content.summary(for: category))
                    .font(.footnote)
                    .foregroundStyle(ReefTheme.muted)
                    .accessibilityIdentifier("library.summary")
            }
            if !typeSize.isAccessibilitySize {
                Button(layout == .grid ? "Show as List" : "Show as Grid",
                       systemImage: layout == .grid ? "list.bullet" : "square.grid.2x2") {
                    layout = layout == .grid ? .list : .grid
                }
                .labelStyle(.iconOnly)
                .font(.body.weight(.medium))
                .foregroundStyle(.white)
                .buttonStyle(.reefIcon)
                .accessibilityIdentifier("library.layout")
                .padding(.trailing, -ReefTheme.Gap.md)
            }
        }
        .padding(.vertical, -6)
    }

    // MARK: - What is in it

    /// Grid or rows: always rows at accessibility text sizes, where three covers side by side can't hold their titles.
    private var effectiveLayout: LibraryLayout {
        typeSize.isAccessibilitySize ? .list : layout
    }

    @ViewBuilder
    private func items(_ content: LibraryContent) -> some View {
        let items = content.items(for: category)
        if effectiveLayout == .grid {
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: ReefTheme.Gap.lg) {
                ForEach(items) { LibraryItemLink(item: $0, content: content, asTile: true) }
            }
        } else {
            ForEach(items) { LibraryItemLink(item: $0, content: content, asTile: false) }
        }
    }

    /// Liked and kept songs together, each once. Liked Songs and Kept Songs keep their own pages.
    @ViewBuilder
    private func songs(_ content: LibraryContent) -> some View {
        let tracks = content.filteredSongs
        if effectiveLayout == .grid {
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: ReefTheme.Gap.lg) {
                ForEach(tracks.indices, id: \.self) { index in
                    TrackTile(queue: tracks, index: index)
                }
            }
        } else {
            ForEach(tracks.indices, id: \.self) { index in
                TrackRow(queue: tracks, index: index)
            }
        }
    }

    /// A list that failed says so, with Retry, and the others still show; one on its way shows a spinner.
    @ViewBuilder
    private func failures(_ content: LibraryContent) -> some View {
        let shows = { (kinds: Set<LibraryCategory>) in category == .all || kinds.contains(category) }
        if shows([.playlists]), case .failed(let message) = content.playlists {
            LoadFailedRow(message: message, retry: retry)
        }
        if shows([.songs, .artists]), let message = content.songsFailure {
            LoadFailedRow(message: message, retry: retry)
        }
        if shows([.albums]), case .failed(let message) = content.albums {
            LoadFailedRow(message: message) {
                let api = settings.api
                Task { await library.loadRecentAlbums(using: api) }
            }
        }
        if content.isPending(category) {
            ProgressView()
                .frame(maxWidth: .infinity)
        }
    }

    /// What to say where a kind has nothing (more) to show.
    private func emptyWords(_ content: LibraryContent) -> String? {
        guard !content.isPending(category), content.failure(of: category) == nil else { return nil }
        let count = category == .all ? content.items(for: .all).count + (content.isSearching ? content.filteredSongs.count : 0)
            : content.count(of: category) ?? 0
        guard count == 0 else { return nil }
        if content.isSearching {
            let kind = category == .all ? "Nothing in your library matches" : "No \(category.title.lowercased()) match"
            return "\(kind) “\(content.query)”."
        }
        return switch category {
        case .all: nil
        case .playlists: "No playlists yet. Make one with the plus button."
        case .songs: "Like or keep a song from its menu and it shows up here."
        case .artists: "Artists from your liked and kept songs show here."
        case .albums: "Albums added to the server's library show here."
        }
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: 3)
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
}

/// One thing in the library besides a song.
enum LibraryItem: Identifiable, Hashable {
    case liked
    case kept
    case playlist(PlaylistSummary)
    case artist(LibraryArtist)
    case album(RecentAlbum)

    var id: String {
        switch self {
        case .liked: "liked"
        case .kept: "kept"
        case .playlist(let playlist): "playlist:\(playlist.id)"
        case .artist(let artist): "artist:\(artist.id)"
        case .album(let album): "album:\(album.id)"
        }
    }

    var name: String {
        switch self {
        case .liked: "Liked Songs"
        case .kept: "Kept Songs"
        case .playlist(let playlist): playlist.name
        case .artist(let artist): artist.name
        case .album(let album): album.name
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

    /// What a kind shows besides songs: liked and kept songs first, pinned whatever the order, then playlists, artists and
    /// albums (or all of those by name).
    func items(for category: LibraryCategory) -> [LibraryItem] {
        let playlists = filteredPlaylists.map(LibraryItem.playlist)
        let artists = filteredArtists.map(LibraryItem.artist)
        let albums = filteredAlbums.map(LibraryItem.album)
        switch category {
        case .all:
            let pinned = [LibraryItem.liked, .kept].filter { matches($0.name) }
            return pinned + sorted(playlists + artists + albums, by: \.name)
        case .playlists: return playlists
        case .songs: return []
        case .artists: return artists
        case .albums: return albums
        }
    }

    /// A kind's lists are still on their way (for everything: none of them has answered).
    func isPending(_ category: LibraryCategory) -> Bool {
        switch category {
        case .all: Self.isPending(playlists) && songsPending && Self.isPending(albums)
        case .playlists: Self.isPending(playlists)
        case .songs, .artists: songsPending && liked.value == nil && kept.value == nil
        case .albums: Self.isPending(albums)
        }
    }

    /// Why a kind's lists didn't load.
    func failure(of category: LibraryCategory) -> String? {
        func message<Value>(_ state: LoadState<Value>) -> String? {
            if case .failed(let message) = state { return message }
            return nil
        }
        return switch category {
        case .all: message(playlists) ?? songsFailure ?? message(albums)
        case .playlists: message(playlists)
        case .songs, .artists: songsFailure
        case .albums: message(albums)
        }
    }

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

/// One library item as a row or a grid tile that opens its page. Albums are shown, not opened (Reef has no library album
/// page); artists show the photo kept for their page, else their Spotify portrait when matched.
private struct LibraryItemLink: View {
    @Environment(ServerSettings.self) private var settings
    let item: LibraryItem
    let content: LibraryContent
    let asTile: Bool
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        Group {
            switch item {
            case .liked:
                NavigationLink(value: BrowseRoute.liked) { label("Playlist · \(LibraryContent.collectionCaption(content.liked))") }
                    .accessibilityIdentifier("library.liked")
            case .kept:
                NavigationLink(value: BrowseRoute.kept) { label("On Android · \(LibraryContent.collectionCaption(content.kept))") }
                    .accessibilityIdentifier("library.kept")
            case .playlist(let playlist):
                NavigationLink(value: BrowseRoute.localPlaylist(playlist.id)) {
                    label("Playlist · \(playlist.count == 1 ? "1 song" : "\(playlist.count) songs")")
                }
                .accessibilityIdentifier("playlist.\(playlist.id)")
            case .artist(let artist):
                NavigationLink(value: artist.route) { label("Artist · \(artist.songsText)") }
                    .accessibilityIdentifier("library.artist.\(artist.id)")
            case .album(let album):
                label(["Album", album.detail].filter { !$0.isEmpty }.joined(separator: " · "))
                    .accessibilityIdentifier("library.album.\(album.id)")
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }

    private func label(_ details: String) -> some View {
        Group {
            if asTile {
                VStack(alignment: .leading, spacing: 2) {
                    art
                        .padding(.bottom, 4)
                    Text(item.name)
                        .font(.footnote.weight(.medium))
                        .lineLimit(2)
                    meta(details, lines: 1)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                HStack(spacing: ReefTheme.Gap.md) {
                    art
                        .frame(width: 64, height: 64)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name)
                            .font(.callout)
                            .lineLimit(2)
                        meta(details, lines: 1)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .spotifyArtworkAccessibility(artworkMatch)
    }

    private func meta(_ details: String, lines: Int) -> some View {
        HStack(spacing: 4) {
            if artworkMatch != nil {
                SpotifyGlyph()
            }
            Text(details)
                .font(.footnote)
                .foregroundStyle(ReefTheme.muted)
                .lineLimit(lines)
        }
    }

    @ViewBuilder
    private var art: some View {
        switch item {
        case .liked:
            CollectionArt(kind: .liked)
        case .kept:
            CollectionArt(kind: .kept)
        case .playlist(let playlist):
            ArtworkView(url: playlist.coverTrackID.flatMap { settings.api.artworkURL(for: $0, size: ArtworkSize.card) })
        case .artist(let artist):
            ArtworkView(url: settings.api.artworkURL(for: artist.coverTrackID, size: ArtworkSize.card),
                        identity: .artist(artist.name), artist: .tile(artist.artistID), isCircle: true,
                        provenance: $artworkMatch)
        case .album(let album):
            ArtworkView(url: album.cover.map { settings.api.coverURL(for: $0, size: ArtworkSize.card) },
                        identity: .album(title: album.name, artist: album.artist), provenance: $artworkMatch)
        }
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

extension RecentAlbum {
    /// Artist and year.
    var detail: String {
        [artist, year.map(String.init)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct PlaylistRowLabel: View {
    @Environment(ServerSettings.self) private var settings
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 56
    let summary: PlaylistSummary

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(url: summary.coverTrackID.flatMap { settings.api.artworkURL(for: $0, size: ArtworkSize.row) })
                .frame(width: artSide, height: artSide)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.name)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(summary.count == 1 ? "1 song" : "\(summary.count) songs")
                    .font(.footnote)
                    .foregroundStyle(ReefTheme.muted)
            }
        }
    }
}

/// Kept tracks (`/api/history`).
struct KeptSongsView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library

    var body: some View {
        SongListView(state: library.kept(on: settings.address), title: "Kept Songs", art: .kept,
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
        SongListView(state: library.liked(on: settings.address), title: "Liked Songs", art: .liked,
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
    let art: CollectionArt.Kind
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
                TintedPage(title: title, tint: art.tint) {
                    PageHeader(art: .collection(art), title: title,
                               detail: PageArt.songs(tracks.count, deletesKept ? "Saved on your Android server" : nil),
                               tracks: tracks) {
                        PageMenu { PageSongActions(tracks: tracks) }
                    }
                } rows: {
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
        .background(ReefTheme.canvas.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reload() }
        .task(id: settings.address) { await reload() }
    }
}
