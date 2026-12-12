import SwiftUI

/// One field for titles, artists, a pasted link or words remembered from a song. Until it is used the page is its name,
/// the white field and tiles to browse by; tapped, the field goes dark and to the top, with Cancel. While it is typed,
/// suggestions show; Return searches (and puts the keyboard away), with songs found by their lyrics in a section of their
/// own.
struct SearchView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(SourceCatalog.self) private var catalog
    @Environment(SearchHistory.self) private var history
    let model: SearchModel
    /// Each entry into the tab: Home's search button focuses the field, the strip leaves the keyboard closed.
    let entry: SearchEntry
    /// Home's feed, whose moods and genres are the tiles to browse by.
    let home: HomeModel
    @FocusState private var fieldFocused: Bool
    /// The field was tapped (and Cancel not yet): recent searches stay while they are scrolled, keyboard or not.
    @State private var isOpen = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var model = model
        let server = settings.address
        let sources = catalog.sources(on: server).value ?? []
        let defaultSource = catalog.defaultSource(on: server)?.key
        let request = model.request(defaultSource: defaultSource)
        let suggestionRequest = model.suggestionRequest(defaultSource: defaultSource, server: server)
        let state = model.state(for: request, on: server)
        let typed = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Searching, from the first tap on the field until Cancel; a query left behind counts too.
        let isActive = isOpen || fieldFocused || !model.query.isEmpty
        // Recent searches: all of them while the field is empty (the keyboard may be scrolled away), the ones holding the text while it is typed (until it is searched: then its
        // results show).
        let recent: [String] = typed.isEmpty
            ? history.entries(on: server)
            : (typed == model.submittedQuery ? [] : history.matches(typed, on: server))
        // The field stands beside what changes under it, so it keeps the keyboard when the page turns from tiles to results.
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if !isActive {
                    RootHeader(title: "Search") {}
                        .padding(.horizontal)
                }
                SearchField(text: $model.query, focused: $fieldFocused, isActive: isActive, submit: submit,
                            clear: clear, cancel: cancel)
                if isActive, pinsScope {
                    SearchScope(source: $model.source, filter: $model.filter, request: request, sources: sources,
                                showsFilters: suggestionRequest == nil && !request.query.isEmpty)
                }
            }
            Group {
                if isActive {
                    List {
                        results(suggestionRequest: suggestionRequest, recent: recent, typed: typed, request: request,
                                state: state, sources: sources, server: server)
                    }
                    .reefList()
                } else {
                    ScrollView {
                        discovery(sources)
                    }
                    .reefCanvas()
                }
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .background(ReefTheme.canvas.ignoresSafeArea())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: isActive)
        .navigationTitle("Search")
        // The page brings its own header. Pages opened from here bring their own bar, with Back.
        .toolbarVisibility(.hidden, for: .navigationBar)
        .onChange(of: fieldFocused) { _, isFocused in
            if isFocused { isOpen = true }
        }
        .task(id: entry.count) {
            // Once per entry, after the tab has appeared (the field can't take focus before it is on screen).
            guard !Task.isCancelled, let focuses = entry.takeFocus() else { return }
            fieldFocused = focuses
            isOpen = focuses
        }
        .task(id: server) {
            await catalog.load(using: settings.api)
        }
        .task(id: server) { home.recover(using: settings.api) }
        .task(id: SearchKey(request: request, submission: model.submission, server: server)) {
            await model.runSearch(request, using: settings.api)
        }
        .task(id: LyricsKey(request: request, submission: model.submission, retry: model.lyricsRetry,
                            server: server)) {
            await model.runLyricsSearch(request, using: settings.api)
        }
        .task(id: suggestionRequest) {
            await model.loadSuggestions(suggestionRequest, using: settings.api)
        }
    }

    @ViewBuilder
    private func discovery(_ sources: [SourceInfo]) -> some View {
        let feed = home.feed(on: settings.address)
        let tiles = moods(feed.value)
        if !tiles.isEmpty {
            BrowseTiles(tiles: tiles)
                .padding(.horizontal)
                .padding(.vertical, ReefTheme.Gap.lg)
        } else if feed.isPending {
            ProgressView("Loading Categories")
                .frame(maxWidth: .infinity)
                .padding(.top, 64)
                .accessibilityIdentifier("search.browse.loading")
        } else {
            ContentUnavailableView("Search Reef", systemImage: "magnifyingglass", description: Text(Self.hint(sources)))
                .padding(.top, 48)
        }
    }

    /// Home's mood and genre shelves.
    private func moods(_ feed: HomeFeed?) -> [MoodTile] {
        (feed?.shelves ?? []).flatMap { shelf -> [MoodTile] in
            guard case .moods(let tiles) = shelf.content else { return [] }
            return tiles
        }
    }

    private static func hint(_ sources: [SourceInfo]) -> String {
        "Find a song, an artist or words you remember"
            + (sources.isEmpty ? "" : " on \(sources.map(\.name).formatted(.list(type: .or)))") + ", or paste a YouTube link."
    }

    @ViewBuilder
    private func results(suggestionRequest: SuggestionRequest?, recent: [String], typed: String, request: SearchRequest,
                         state: LoadState<SearchResults>, sources: [SourceInfo], server: ServerAddress) -> some View {
        @Bindable var model = model
        if let suggestionRequest {
            if !recent.isEmpty {
                RecentSearchesSection(entries: recent, showsClear: false, search: searchAgain,
                                      remove: { history.remove($0, on: server) }, clear: {})
                    .reefRow()
            }
            SuggestionSections(suggestions: model.suggestions(for: suggestionRequest),
                               sourceName: sources.first { $0.key == suggestionRequest.source }?.name,
                               search: searchAgain, fill: { model.query = $0 }, onSelect: dismissKeyboard)
                .reefRow()
        } else {
            Section {
                if !pinsScope {
                    SearchScope(source: $model.source, filter: $model.filter, request: request, sources: sources)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                }
                if !request.query.isEmpty, let source = sources.first(where: { $0.key == request.source }),
                   source.catalogOnly {
                    // A catalog source's songs aren't its own audio: say so where its songs are.
                    Text("\(source.name) songs play as a matched recording from YouTube.")
                        .font(.footnote)
                        .foregroundStyle(ReefTheme.muted)
                        .accessibilityIdentifier("search.source.matched")
                }
            }
            .reefRow()
            if !recent.isEmpty {
                RecentSearchesSection(entries: recent, showsClear: typed.isEmpty, search: searchAgain,
                                      remove: { history.remove($0, on: server) },
                                      clear: { history.clear(on: server) })
                    .reefRow()
            } else if state == .idle {
                Text(Self.hint(sources))
                    .font(.subheadline)
                    .foregroundStyle(ReefTheme.muted)
                    .reefRow()
            }
            SearchStateRow(state: state, query: request.query, retry: model.retry)
            SearchResultsContent(state: state, onSelect: dismissKeyboard)
                .reefRow()
            if let lyrics = model.lyricsMatches(for: request, on: server) {
                LyricsMatchesSection(state: lyrics, retry: model.retryLyrics, onSelect: dismissKeyboard)
                    .reefRow()
            }
        }
    }

    /// The source and the filter stay in view under the field while the results scroll; at accessibility text sizes
    /// they would leave the results no room, so they scroll with them.
    private var pinsScope: Bool { !typeSize.isAccessibilitySize }

    /// Return: the keyboard goes away first, then the search starts (and is recorded as a recent search).
    private func submit() {
        dismissKeyboard()
        model.submit(recordingIn: history, on: settings.address)
    }

    /// A suggested completion or a recent search: searched like Return, with the source and filter as they are.
    private func searchAgain(_ text: String) {
        dismissKeyboard()
        model.submit(suggestion: text, recordingIn: history, on: settings.address)
    }

    private func clear() {
        model.clear()
        fieldFocused = true
    }

    private func dismissKeyboard() {
        fieldFocused = false
    }

    /// With the keyboard up over something typed, only the keyboard goes; otherwise the whole search, back to the tiles.
    private func cancel() {
        if fieldFocused, !model.query.isEmpty {
            dismissKeyboard()
        } else {
            model.clear()
            dismissKeyboard()
            isOpen = false
        }
    }

    /// A new query, source, filter, submission or server cancels the running search and starts another.
    private struct SearchKey: Equatable {
        let request: SearchRequest
        let submission: Int
        let server: ServerAddress
    }

    /// The same for the lyrics section, which its own Retry also restarts.
    private struct LyricsKey: Equatable {
        let request: SearchRequest
        let submission: Int
        let retry: Int
        let server: ServerAddress
    }
}

/// The field, pinned over the page: never scrolled away. White with dark words until it is used, then dark, with Cancel
/// beside it. Clear empties it (and the results and suggestions) at once.
private struct SearchField: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let isActive: Bool
    let submit: () -> Void
    let clear: () -> Void
    let cancel: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: ReefTheme.Gap.sm) {
            HStack(spacing: ReefTheme.Gap.sm) {
                Image(systemName: "magnifyingglass")
                    .font(isActive ? .callout : .title3.weight(.medium))
                    .foregroundStyle(isActive ? AnyShapeStyle(ReefTheme.muted) : AnyShapeStyle(Color.black))
                    .accessibilityHidden(true)
                TextField("Songs, artists, lyrics or a link", text: $text,
                          prompt: Text("Songs, artists, lyrics or a link")
                              .foregroundStyle(isActive ? ReefTheme.prompt : Color(white: 0.25)))
                    .font(.callout)
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused(focused)
                    .onSubmit(submit)
                    .accessibilityAddTraits(.isSearchField)
                    .accessibilityIdentifier("search.field")
                if !text.isEmpty {
                    Button("Clear", systemImage: "xmark.circle", action: clear)
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.white)
                        .buttonStyle(.reefIcon)
                        .accessibilityIdentifier("search.clear")
                }
            }
            .padding(.leading, ReefTheme.Gap.md)
            .padding(.trailing, text.isEmpty ? ReefTheme.Gap.md : 0)
            .frame(minHeight: isActive ? ReefTheme.minTap : 48)
            .background(isActive ? AnyShapeStyle(ReefTheme.fill) : AnyShapeStyle(Color.white),
                        in: RoundedRectangle(cornerRadius: ReefTheme.Radius.control, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { focused.wrappedValue = true }
            if isActive {
                Button("Cancel", action: cancel)
                    .buttonStyle(OutlinePillButtonStyle())
                    .accessibilityHint(focused.wrappedValue && !text.isEmpty ? "Puts the keyboard away"
                                       : "Leaves the search")
                    .accessibilityIdentifier("search.cancel")
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        // Like the system search bar, the field stops growing at the largest sizes; the list under it keeps them.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal)
        .padding(.vertical, isActive ? ReefTheme.Gap.sm : ReefTheme.Gap.xs)
    }
}

/// What a search covers, on one row: the source, then (for YouTube) the kind of result. At accessibility text sizes
/// the kinds take a row of their own.
private struct SearchScope: View {
    @Binding var source: String?
    @Binding var filter: SearchFilter
    let request: SearchRequest
    let sources: [SourceInfo]
    /// Off while suggestions show: they aren't filtered.
    var showsFilters = true
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: ReefTheme.Gap.sm))
        layout {
            SourcePicker(selection: $source, current: request.source, sources: sources)
                .padding(.leading)
            if showsFilters, request.effectiveFilter != nil {
                FilterBar(selection: $filter)
                    .padding(.leading, typeSize.isAccessibilitySize || sources.isEmpty ? ReefTheme.Gap.lg : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, ReefTheme.Gap.xs)
    }
}

/// What the typed text suggests: completions to search (or to take into the field), then songs (playing them), artists, public
/// YouTube Music playlists and the listener's saved playlists (opening their pages), at most three of each. Each row
/// keeps its own context menu; a tap puts the keyboard away first.
private struct SuggestionSections: View {
    let suggestions: SearchSuggestions?
    /// The source the songs come from.
    let sourceName: String?
    let search: (String) -> Void
    /// Puts a completion in the field to go on typing from.
    let fill: (String) -> Void
    let onSelect: () -> Void

    var body: some View {
        let found = suggestions ?? SearchSuggestions()
        if !found.queries.isEmpty {
            Section {
                ForEach(found.queries, id: \.self) { text in
                    HStack(spacing: 0) {
                        Button {
                            search(text)
                        } label: {
                            HStack(spacing: ReefTheme.Gap.md) {
                                Image(systemName: "magnifyingglass")
                                    .foregroundStyle(.white)
                                    .frame(width: 24)
                                    .accessibilityHidden(true)
                                Text(text)
                                    .font(.callout)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 40)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Searches for this")
                        .accessibilityIdentifier("search.suggestion.query")
                        Button("Use “\(text)”", systemImage: "arrow.up.left") { fill(text) }
                            .labelStyle(.iconOnly)
                            .font(.callout)
                            .foregroundStyle(ReefTheme.muted)
                            .buttonStyle(.reefIcon)
                            .accessibilityHint("Puts it in the field, to go on typing")
                            .accessibilityIdentifier("search.suggestion.fill")
                    }
                    .padding(.trailing, -ReefTheme.Gap.md)
                    .padding(.vertical, -ReefTheme.Gap.sm)
                }
            }
        }
        if !found.songs.isEmpty {
            Section {
                ForEach(found.songs.indices, id: \.self) { index in
                    TrackRow(queue: found.songs, index: index, onSelect: onSelect, adaptsToAccessibilityText: true)
                }
            } header: {
                header(sourceName.map { "Songs · \($0)" } ?? "Songs", id: "songs")
            }
        }
        if !found.artists.isEmpty {
            Section {
                ForEach(found.artists) { card in
                    BrowseCardRow(card: card, onSelect: onSelect, adaptsToAccessibilityText: true)
                }
            } header: {
                header("Artists on YouTube Music", id: "artists")
            }
        }
        if !found.publicPlaylists.isEmpty {
            Section {
                ForEach(found.publicPlaylists) { card in
                    BrowseCardRow(card: card, onSelect: onSelect, adaptsToAccessibilityText: true)
                        .accessibilityHint("Opens this public playlist from YouTube Music")
                }
            } header: {
                header("Playlists on YouTube Music", id: "publicPlaylists")
            }
        }
        if !found.savedPlaylists.isEmpty {
            Section {
                ForEach(found.savedPlaylists) { playlist in
                    SavedPlaylistRow(playlist: playlist, onSelect: onSelect)
                }
            } header: {
                header("Your Saved Playlists", id: "savedPlaylists")
            }
        }
        if found.isEmpty {
            Group {
                if found.pending.isEmpty {
                    Text("No suggestions. Press Search to look in \(sourceName ?? "Reef").")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView("Finding suggestions")
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, ReefTheme.Gap.md)
            .accessibilityIdentifier("search.suggestions.state")
        }
    }

    private func header(_ title: String, id: String) -> some View {
        ListHeading(title)
            .accessibilityIdentifier("search.suggestions.\(id)")
    }
}

/// Searches submitted on this server, newest first: a tap searches again (keyboard away first), the X or a swipe forgets
/// one, Clear forgets them all.
private struct RecentSearchesSection: View {
    let entries: [String]
    let showsClear: Bool
    let search: (String) -> Void
    let remove: (String) -> Void
    let clear: () -> Void

    var body: some View {
        Section {
            ForEach(entries, id: \.self) { text in
                HStack(spacing: ReefTheme.Gap.sm) {
                    Button {
                        search(text)
                    } label: {
                        Label {
                            Text(text)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        } icon: {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(ReefTheme.muted)
                        }
                        .frame(maxWidth: .infinity, minHeight: ReefTheme.minTap, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(text)
                    .accessibilityHint("Searches for this again")
                    .accessibilityIdentifier("search.recent.item")
                    Button("Remove", systemImage: "xmark") {
                        remove(text)
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.reefIcon)
                    .accessibilityLabel("Remove “\(text)” from recent searches")
                    .accessibilityIdentifier("search.recent.remove")
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { remove(text) }
                }
            }
        } header: {
            HStack {
                ListHeading("Recent searches")
                    .accessibilityIdentifier("search.recent")
                Spacer(minLength: ReefTheme.Gap.sm)
                if showsClear {
                    Button("Clear", action: clear)
                        .font(.footnote.bold())
                        .frame(minHeight: ReefTheme.minTap)
                        .foregroundStyle(ReefTheme.muted)
                        .accessibilityLabel("Clear recent searches")
                        .accessibilityIdentifier("search.recent.clear")
                }
            }
        }
    }
}

/// One of the listener's own playlists on this server: opens its page, never YouTube Music's.
private struct SavedPlaylistRow: View {
    @Environment(\.openRoute) private var openRoute
    @Environment(ServerSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 48
    let playlist: PlaylistSummary
    let onSelect: () -> Void

    var body: some View {
        Button {
            onSelect()
            openRoute(.localPlaylist(playlist.id))
        } label: {
            HStack(spacing: 12) {
                // Library's row, with the art capped: at accessibility sizes the name and count keep the width.
                let side = typeSize.isAccessibilitySize ? min(artSide, 56) : artSide
                ArtworkView(url: playlist.coverTrackID.flatMap {
                    settings.api.artworkURL(for: $0, size: ArtworkSize.row)
                })
                .frame(width: side, height: side)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    Text("Playlist · \(playlist.count == 1 ? "1 song" : "\(playlist.count) songs")")
                        .font(.footnote)
                        .foregroundStyle(ReefTheme.muted)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens your saved playlist")
        .accessibilityIdentifier("search.saved.\(playlist.id)")
    }
}

/// Songs found by their words, under the ordinary results and independent of them: its own loading row, and a
/// failure with its own Retry. Empty, it isn't shown.
private struct LyricsMatchesSection: View {
    let state: LoadState<[Track]>
    let retry: () -> Void
    let onSelect: () -> Void

    var body: some View {
        switch state {
        case .idle:
            EmptyView()
        case .loaded(let tracks) where tracks.isEmpty:
            EmptyView()
        case .loading:
            Section {
                ProgressView("Searching lyrics")
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("search.lyrics.loading")
            } header: {
                header
            }
        case .failed(let message):
            Section {
                VStack(alignment: .leading, spacing: ReefTheme.Gap.sm) {
                    Label("Lyrics search failed. \(message)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                    Button("Retry", action: retry)
                        .buttonStyle(.reefQuiet)
                        .controlSize(.small)
                        .accessibilityIdentifier("search.lyrics.retry")
                }
                .padding(.vertical, ReefTheme.Gap.xs)
            } header: {
                header
            }
        case .loaded(let tracks):
            Section {
                ForEach(tracks.indices, id: \.self) { index in
                    TrackRow(queue: tracks, index: index, onSelect: onSelect, adaptsToAccessibilityText: true)
                }
            } header: {
                header
            }
        }
    }

    private var header: some View {
        ListHeading("Found in the lyrics")
            .accessibilityIdentifier("search.lyrics")
    }
}

/// The source being searched, by logo and name. Tapped, the system menu lists every source the server has on, the
/// current one checked (the server's default until the listener picks another); picking one searches the same words
/// there. A server with one source has nothing to pick: its name alone, not a button. Should the picked source be turned
/// off meanwhile, the button asks for another.
private struct SourcePicker: View {
    @Binding var selection: String?
    let current: String?
    let sources: [SourceInfo]
    @ScaledMetric(relativeTo: .subheadline) private var logoSize: CGFloat = 20

    var body: some View {
        let source = sources.first { $0.key == current }
        if !sources.isEmpty {
            if sources.count > 1 || source == nil {
                Menu {
                    Picker("Source", selection: Binding(get: { current }, set: { selection = $0 })) {
                        ForEach(sources) { source in
                            Label {
                                Text(source.name)
                            } icon: {
                                SourceLogo.menuImage(source.key)
                            }
                            .tag(Optional(source.key))
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    label(source, isButton: true)
                        .padding(.leading, 6)
                        .padding(.trailing, ReefTheme.Gap.md)
                        .frame(minHeight: 32)
                        .background(ReefTheme.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(ReefTheme.chipEdge, lineWidth: 1))
                        .frame(minHeight: ReefTheme.minTap)
                        .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
                .accessibilityLabel("Source")
                .accessibilityValue(details(source))
                .accessibilityHint("Picks where Reef searches")
                .accessibilityInputLabels(["Source", source?.name ?? "Choose a source"])
                .accessibilityIdentifier("search.source")
            } else {
                label(source, isButton: false)
                    .frame(minHeight: ReefTheme.minTap)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Source")
                    .accessibilityValue(details(source))
                    .accessibilityIdentifier("search.source")
            }
        }
    }

    private func label(_ source: SourceInfo?, isButton: Bool) -> some View {
        HStack(spacing: 6) {
            if let source {
                SourceLogo(key: source.key, size: min(logoSize, 40))
            }
            Text(source?.name ?? "Choose a source")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            if isButton {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(ReefTheme.accent)
            }
        }
        .fixedSize()
    }

    private func details(_ source: SourceInfo?) -> String {
        guard let source else { return "None picked" }
        var parts = [source.name]
        if source.isDefault { parts.append("Default") }
        if source.catalogOnly { parts.append("Matched audio") }
        return parts.joined(separator: ", ")
    }
}

/// YouTube result kinds, as a row of toggles that scrolls sideways beside the source, off the screen's edge.
private struct FilterBar: View {
    @Binding var selection: SearchFilter

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: ReefTheme.Gap.sm) {
                ForEach(SearchFilter.allCases, id: \.self) { filter in
                    ChipButton(title: filter.title, isSelected: filter == selection) {
                        selection = filter
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.trailing, ReefTheme.Gap.lg, for: .scrollContent)
        .accessibilityIdentifier("search.filters")
    }
}

/// Idle, loading, failed and empty: a row under the source and filters, never drawn over them, that scrolls with
/// the list (so a long description and Retry stay reachable at the largest text sizes).
private struct SearchStateRow: View {
    let state: LoadState<SearchResults>
    let query: String
    let retry: () -> Void

    var body: some View {
        Group {
            switch state {
            case .idle:
                EmptyView()
            case .loading:
                ProgressView("Searching")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            case .failed(let message):
                LoadFailedView(title: "Search Failed", message: message, isPage: false, retry: retry)
            case .loaded(let results) where results.isEmpty:
                ContentUnavailableView.search(text: query)
            case .loaded:
                EmptyView()
            }
        }
        .reefRow()
    }
}

private struct SearchResultsContent: View {
    let state: LoadState<SearchResults>
    let onSelect: () -> Void

    var body: some View {
        if case .loaded(let results) = state {
            switch results {
            case .tracks(let tracks):
                Section {
                    ForEach(tracks.indices, id: \.self) { index in
                        TrackRow(queue: tracks, index: index, onSelect: onSelect, adaptsToAccessibilityText: true)
                    }
                }
            case .cards(let cards):
                Section {
                    ForEach(cards) { card in
                        BrowseCardRow(card: card, onSelect: onSelect, adaptsToAccessibilityText: true)
                    }
                }
            case .link(let link):
                Section(heading: link.title ?? (link.kind == .track ? "Linked Song" : "Linked Playlist")) {
                    ForEach(link.tracks.indices, id: \.self) { index in
                        TrackRow(queue: link.tracks, index: index, onSelect: onSelect, adaptsToAccessibilityText: true)
                    }
                }
            case .all(let all):
                AllResultsSections(results: all, onSelect: onSelect)
            }
        }
    }
}

private struct AllResultsSections: View {
    let results: SearchAllResults
    let onSelect: () -> Void

    var body: some View {
        if results.fallback {
            Label("YouTube Music isn't answering, so only songs are shown.", systemImage: "info.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if let top = results.top {
            Section(heading: "Top result") {
                if let track = top.track {
                    TrackRow(queue: [track], index: 0, onSelect: onSelect, adaptsToAccessibilityText: true)
                } else {
                    BrowseCardRow(card: top, onSelect: onSelect, adaptsToAccessibilityText: true)
                }
            }
        }
        if !results.songs.isEmpty {
            Section(heading: "Songs") {
                ForEach(results.songs.indices, id: \.self) { index in
                    TrackRow(queue: results.songs, index: index, onSelect: onSelect, adaptsToAccessibilityText: true)
                }
            }
        }
        cardSection("Albums", results.albums)
        cardSection("Artists", results.artists)
        cardSection("Playlists", results.playlists)
        if !results.videos.isEmpty {
            Section(heading: "Videos") {
                ForEach(results.videos.indices, id: \.self) { index in
                    TrackRow(queue: results.videos, index: index, onSelect: onSelect, adaptsToAccessibilityText: true)
                }
            }
        }
    }

    @ViewBuilder
    private func cardSection(_ title: String, _ cards: [BrowseCard]) -> some View {
        if !cards.isEmpty {
            Section(heading: title) {
                ForEach(cards) { card in
                    BrowseCardRow(card: card, onSelect: onSelect, adaptsToAccessibilityText: true)
                }
            }
        }
    }
}
