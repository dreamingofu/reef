import SwiftUI

/// One field for titles, artists, a pasted link or words remembered from a song. While it is typed, suggestions
/// show; Return searches (and puts the keyboard away), with songs found by their lyrics in a section of their own.
struct SearchView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(SourceCatalog.self) private var catalog
    @Environment(SearchHistory.self) private var history
    let model: SearchModel
    /// Each entry into the tab: Home's search pill focuses the field, the tab bar leaves the keyboard closed.
    let entry: SearchEntry
    @FocusState private var fieldFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        @Bindable var model = model
        let server = settings.address
        let sources = catalog.sources(on: server).value ?? []
        let defaultSource = catalog.defaultSource(on: server)?.key
        let request = model.request(defaultSource: defaultSource)
        let suggestionRequest = model.suggestionRequest(defaultSource: defaultSource, server: server)
        let state = model.state(for: request, on: server)
        let typed = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Recent searches: all of them while the field is empty (focused or not: at the largest text sizes reaching them
        // scrolls the keyboard away), the ones holding the text while it is typed (until it is searched: then its
        // results show).
        let recent: [String] = typed.isEmpty
            ? history.entries(on: server)
            : (typed == model.submittedQuery ? [] : history.matches(typed, on: server))
        List {
            if let suggestionRequest {
                if !recent.isEmpty {
                    RecentSearchesSection(entries: recent, showsClear: false, search: searchAgain,
                                          remove: { history.remove($0, on: server) }, clear: {})
                        .reefRow()
                }
                SuggestionSections(suggestions: model.suggestions(for: suggestionRequest),
                                   sourceName: sources.first { $0.key == suggestionRequest.source }?.name,
                                   search: searchAgain,
                                   onSelect: dismissKeyboard)
                    .reefRow()
            } else {
                Section {
                    if !pinsScope {
                        SearchScope(source: $model.source, filter: $model.filter, request: request, sources: sources)
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                    }
                    if let source = sources.first(where: { $0.key == request.source }), source.catalogOnly {
                        // A catalog source's songs aren't its own audio: say so where its songs are.
                        Text("\(source.name) songs play as a matched recording from YouTube or Monochrome.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("search.source.matched")
                    }
                }
                .listRowSeparator(.hidden)
                .reefRow()
                if !recent.isEmpty {
                    RecentSearchesSection(entries: recent, showsClear: typed.isEmpty, search: searchAgain,
                                          remove: { history.remove($0, on: server) },
                                          clear: { history.clear(on: server) })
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
        .reefList()
        .scrollDismissesKeyboard(.immediately)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                SearchField(text: $model.query, focused: $fieldFocused, submit: submit, clear: clear)
                if pinsScope, suggestionRequest == nil {
                    SearchScope(source: $model.source, filter: $model.filter, request: request, sources: sources)
                }
            }
            .background(ReefTheme.canvas)
        }
        .navigationTitle("Search")
        // The field is this page's header: a bar over it would only push the results down. Pages opened from here
        // bring their own bar, with Back.
        .toolbarVisibility(.hidden, for: .navigationBar)
        .task(id: entry.count) {
            // Once per entry, after the tab has appeared (the field can't take focus before it is on screen).
            guard !Task.isCancelled, let focuses = entry.takeFocus() else { return }
            fieldFocused = focuses
        }
        .task(id: server) {
            await catalog.load(using: settings.api)
        }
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

/// The field, pinned over the list: never scrolled away. Clear empties it (and the results and suggestions) at once;
/// Cancel, shown while the keyboard is up, only puts the keyboard away.
private struct SearchField: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let submit: () -> Void
    let clear: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: ReefTheme.Gap.sm) {
            HStack(spacing: ReefTheme.Gap.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Songs, artists, lyrics or a link", text: $text,
                          prompt: .reefPrompt("Songs, artists, lyrics or a link"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused(focused)
                    .onSubmit(submit)
                    .accessibilityAddTraits(.isSearchField)
                    .accessibilityIdentifier("search.field")
                if !text.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill", action: clear)
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .buttonStyle(.reefIcon)
                        .accessibilityIdentifier("search.clear")
                }
            }
            .padding(.leading, ReefTheme.Gap.lg)
            .padding(.trailing, text.isEmpty ? ReefTheme.Gap.lg : ReefTheme.Gap.xs)
            .frame(minHeight: ReefTheme.minTap + 4)
            .reefSurface(radius: ReefTheme.Radius.control)
            .contentShape(Rectangle())
            .onTapGesture { focused.wrappedValue = true }
            if focused.wrappedValue {
                Button {
                    focused.wrappedValue = false
                } label: {
                    // At accessibility sizes the word would squeeze the field: the keyboard symbol instead.
                    if typeSize.isAccessibilitySize {
                        Label("Cancel", systemImage: "keyboard.chevron.compact.down")
                            .labelStyle(.iconOnly)
                    } else {
                        Text("Cancel")
                    }
                }
                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                .accessibilityLabel("Cancel")
                .accessibilityHint("Puts the keyboard away")
                .accessibilityIdentifier("search.cancel")
            }
        }
        // Like the system search bar, the field stops growing at the largest sizes; the list under it keeps them.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .padding(.horizontal)
        .padding(.vertical, ReefTheme.Gap.sm)
    }
}

/// What a search covers: the source, then (for YouTube) the kind of result, one row each.
private struct SearchScope: View {
    @Binding var source: String?
    @Binding var filter: SearchFilter
    let request: SearchRequest
    let sources: [SourceInfo]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SourcePicker(selection: $source, current: request.source, sources: sources)
            if request.effectiveFilter != nil {
                FilterBar(selection: $filter)
            }
        }
    }
}

extension View {
    /// A sideways row of Search's scope: its content starts at the page's margin and scrolls off the edge.
    fileprivate func scopeRow() -> some View {
        scrollIndicators(.hidden)
            .scrollClipDisabled()
            .contentMargins(.horizontal, ReefTheme.Gap.sm, for: .scrollContent)
            .padding(.horizontal, ReefTheme.Gap.sm)
    }
}

/// What the typed text suggests: a row of completions to search, then songs (playing them), artists, public
/// YouTube Music playlists and the listener's saved playlists (opening their pages), at most three of each. Each row
/// keeps its own context menu; a tap puts the keyboard away first.
private struct SuggestionSections: View {
    let suggestions: SearchSuggestions?
    /// The source the songs come from.
    let sourceName: String?
    let search: (String) -> Void
    let onSelect: () -> Void

    var body: some View {
        let found = suggestions ?? SearchSuggestions()
        if !found.queries.isEmpty {
            // One row of completions, so the songs under it stay above the keyboard.
            Section {
                ScrollView(.horizontal) {
                    HStack(spacing: ReefTheme.Gap.sm) {
                        ForEach(found.queries, id: \.self) { text in
                            ChipButton(title: text, systemImage: "magnifyingglass", isSelected: false) {
                                search(text)
                            }
                            .accessibilityHint("Searches for this")
                            .accessibilityIdentifier("search.suggestion.query")
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Suggested searches")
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
                    Text("No suggestions. Press Search to look everywhere.")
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
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        } icon: {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(.secondary)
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
                ListHeading("Recent Searches")
                    .accessibilityIdentifier("search.recent")
                Spacer(minLength: ReefTheme.Gap.sm)
                if showsClear {
                    Button("Clear", action: clear)
                        .font(.subheadline)
                        .frame(minHeight: ReefTheme.minTap)
                        .foregroundStyle(ReefTheme.accent)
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
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 52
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
                        .foregroundStyle(.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    Text(playlist.count == 1 ? "1 song" : "\(playlist.count) songs")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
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
        ListHeading("Lyrics Matches")
            .accessibilityIdentifier("search.lyrics")
    }
}

/// The server's sources, as a strip of logos that scrolls sideways; the default is picked until the listener picks
/// another. The picked one opens into a pill that spells out its name.
private struct SourcePicker: View {
    @Binding var selection: String?
    let current: String?
    let sources: [SourceInfo]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var logoSize: CGFloat = 32

    var body: some View {
        if sources.count > 1 {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: ReefTheme.Gap.xs) {
                        ForEach(sources) { source in
                            SourceItem(source: source, isSelected: source.key == current,
                                       logoSize: min(logoSize, 56)) {
                                selection = source.key
                            }
                            .id(source.key)
                        }
                    }
                    .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: current)
                }
                .scopeRow()
                .onAppear { proxy.scrollTo(current) }
                // A logo picked half out of view slides wholly into it.
                .onChange(of: current) {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { proxy.scrollTo(current) }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Source")
            .accessibilityIdentifier("search.source")
        }
    }
}

/// One source: its logo, a 44-point (or larger) button whose name, "Default" and "Matched audio" are spoken (Voice
/// Control takes the name). Picked, its name shows beside the logo in a red-edged pill.
private struct SourceItem: View {
    let source: SourceInfo
    let isSelected: Bool
    let logoSize: CGFloat
    let action: () -> Void

    var body: some View {
        let pill = RoundedRectangle(cornerRadius: ReefTheme.Radius.cover, style: .continuous)
        HStack(spacing: 2) {
            Button(action: action) {
                SourceLogo(key: source.key, size: logoSize)
                    .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(source.name)
            .accessibilityValue(details)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityInputLabels([source.name])
            .accessibilityIdentifier("search.source.\(source.key)")
            if isSelected {
                Text(source.name)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize()
                    .padding(.trailing, ReefTheme.Gap.md)
                    .accessibilityLabel(source.isDefault ? "Source: \(source.name), Default" : "Source: \(source.name)")
                    .accessibilityIdentifier("search.source.current")
            }
        }
        .background(isSelected ? ReefTheme.surface : .clear, in: pill)
        .overlay(pill.strokeBorder(isSelected ? ReefTheme.accent : .clear, lineWidth: 1.5))
    }

    private var details: String {
        [source.isDefault ? "Default" : nil, source.catalogOnly ? "Matched audio" : nil]
            .compactMap(\.self).joined(separator: ", ")
    }
}

/// YouTube result kinds, as a row of toggles that scrolls sideways inside its row.
private struct FilterBar: View {
    @Binding var selection: SearchFilter

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(SearchFilter.allCases, id: \.self) { filter in
                    ChipButton(title: filter.title, isSelected: filter == selection) {
                        selection = filter
                    }
                }
            }
        }
        .scopeRow()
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
                ContentUnavailableView("Search Reef", systemImage: "magnifyingglass",
                                       description: Text("Find songs, albums and artists, words you remember from "
                                                         + "a song, or paste a YouTube link."))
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
        .listRowSeparator(.hidden)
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
            Section(heading: "Top Result") {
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
