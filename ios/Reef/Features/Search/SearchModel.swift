import Foundation
import Observation

/// What a search found.
enum SearchResults: Equatable, Sendable {
    /// Songs from one source (or YouTube videos).
    case tracks([Track])
    /// YouTube's grouped results (`/api/search/all`).
    case all(SearchAllResults)
    /// YouTube Music albums, artists or playlists.
    case cards([BrowseCard])
    /// The tracks behind a pasted link.
    case link(LinkResult)

    var isEmpty: Bool {
        switch self {
        case .tracks(let tracks): tracks.isEmpty
        case .all(let all): all.isEmpty
        case .cards(let cards): cards.isEmpty
        case .link(let link): link.tracks.isEmpty
        }
    }
}

/// The query, source and filter the Search tab asks for; a new one cancels the running search.
struct SearchRequest: Equatable, Sendable {
    let query: String
    /// nil: the server's default source.
    let source: String?
    let filter: SearchFilter

    /// A pasted YouTube / YouTube Music link opens through `/api/link`, whatever the source.
    var isLink: Bool { LinkResult.isSupportedLink(query) }

    /// Filters exist for YouTube only.
    var effectiveFilter: SearchFilter? {
        source == "yt" && !isLink ? filter : nil
    }
}

/// What the field's text suggests while it is typed, before it is searched: completions, then up to three each of
/// songs (the picked source's), artists and public playlists (YouTube Music's catalog) and the listener's own saved
/// playlists. Each group fills in as its answer arrives; a group that fails stays empty.
struct SearchSuggestions: Equatable, Sendable {
    enum Group: CaseIterable, Hashable, Sendable {
        case queries, songs, catalog, saved
    }

    static let limit = 3

    var queries: [String] = []
    var songs: [Track] = []
    var artists: [BrowseCard] = []
    /// YouTube Music's public playlists (`/api/playlist/<id>`).
    var publicPlaylists: [BrowseCard] = []
    /// The listener's own playlists on this server (`/api/playlists/<id>`) whose name holds the text.
    var savedPlaylists: [PlaylistSummary] = []
    /// The groups still on their way.
    var pending = Set(Group.allCases)

    var isEmpty: Bool {
        queries.isEmpty && songs.isEmpty && artists.isEmpty && publicPlaylists.isEmpty && savedPlaylists.isEmpty
    }
}

/// The text, source and server suggestions are asked for; another's are never shown.
struct SuggestionRequest: Hashable, Sendable {
    let query: String
    /// nil: the server's default source.
    let source: String?
    let server: ServerAddress
}

@MainActor
@Observable
final class SearchModel {
    /// Suggestions wait for this many characters, and until typing pauses this long.
    static let suggestionMinimum = 2
    static let suggestionDelay: Duration = .milliseconds(300)

    var query = ""
    /// The picked source; nil until the listener picks one (the server's default is used meanwhile).
    var source: String?
    var filter: SearchFilter = .all
    /// Bumped on every submit (and Retry), so the same text searches again.
    private(set) var submission = 0
    private(set) var submittedQuery = ""
    private(set) var state: LoadState<SearchResults> = .idle
    /// The server and request `state` answers; another server's or request's rows are never shown.
    private var stateServer: ServerAddress?
    private var stateRequest: SearchRequest?
    @ObservationIgnored private var searchGeneration = 0
    /// The suggestions for `suggestionsRequest`, while it is the latest one asked for.
    private var suggestionsState: SearchSuggestions?
    private var suggestionsRequest: SuggestionRequest?
    @ObservationIgnored private var suggestionGeneration = 0
    /// Songs by their words, beside the ordinary results; `lyricsRequest` and `lyricsServer` are what it answers.
    private var lyricsState: LoadState<[Track]> = .idle
    private var lyricsServer: ServerAddress?
    private var lyricsRequest: SearchRequest?
    @ObservationIgnored private var lyricsGeneration = 0
    /// Bumped by the lyrics section's Retry: only that section searches again.
    private(set) var lyricsRetry = 0
    @ObservationIgnored private let sleeper: any Sleeper

    init(sleeper: any Sleeper = TaskSleeper()) {
        self.sleeper = sleeper
    }

    /// Searches the field's text (Return). With `history` and `server`, the search is recorded there: only submitted
    /// text is, never what is typed on the way.
    func submit(recordingIn history: SearchHistory? = nil, on server: ServerAddress? = nil) {
        submittedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        submission += 1
        clearSuggestions()
        if let history, let server {
            history.record(submittedQuery, on: server)
        }
    }

    /// Another server: its sources, results and suggestions start over, and answers still on their way from the old
    /// one are dropped.
    func reset() {
        query = ""
        source = nil
        filter = .all
        submittedQuery = ""
        submission += 1
        searchGeneration += 1
        state = .idle
        stateServer = nil
        stateRequest = nil
        lyricsGeneration += 1
        lyricsState = .idle
        lyricsServer = nil
        lyricsRequest = nil
        clearSuggestions()
    }

    /// Searches a suggested completion or a recent search, with the source and filter as they are.
    func submit(suggestion: String, recordingIn history: SearchHistory? = nil, on server: ServerAddress? = nil) {
        query = suggestion
        submit(recordingIn: history, on: server)
    }

    /// The field's clear button: no text, no results, no suggestions, at once.
    func clear() {
        query = ""
        submittedQuery = ""
        clearSuggestions()
    }

    func retry() {
        submission += 1
    }

    func retryLyrics() {
        lyricsRetry += 1
    }

    /// The request for the current query, source and filter. `defaultSource` is the server's, once known.
    func request(defaultSource: String?) -> SearchRequest {
        SearchRequest(query: submittedQuery, source: source ?? defaultSource, filter: filter)
    }

    /// The results to show for `request` on `server`: still loading until a search for exactly that has started.
    func state(for request: SearchRequest, on server: ServerAddress) -> LoadState<SearchResults> {
        if request.query.isEmpty {
            return .idle
        }
        return stateServer == server && stateRequest == request ? state : .loading
    }

    /// Only the latest search publishes, and only its own request's answer.
    func runSearch(_ request: SearchRequest, using api: ReefAPI) async {
        searchGeneration += 1
        let generation = searchGeneration
        stateServer = api.server
        stateRequest = request
        guard !request.query.isEmpty else {
            state = .idle
            return
        }
        state = .loading
        let result: LoadState<SearchResults>
        do {
            result = .loaded(try await Self.fetch(request, using: api))
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        guard generation == searchGeneration, !Task.isCancelled else { return }
        state = result
    }

    // MARK: - Suggestions

    /// What the field's text asks suggestions for: nil while it is shorter than `suggestionMinimum`, a link, or what
    /// was last searched (its results show instead).
    func suggestionRequest(defaultSource: String?, server: ServerAddress) -> SuggestionRequest? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= Self.suggestionMinimum, !LinkResult.isSupportedLink(text), text != submittedQuery else {
            return nil
        }
        return SuggestionRequest(query: text, source: source ?? defaultSource, server: server)
    }

    /// The suggestions to show for `request`: nil until the latest load asked for exactly that has started.
    func suggestions(for request: SuggestionRequest) -> SearchSuggestions? {
        suggestionsRequest == request ? suggestionsState : nil
    }

    /// Drops the suggestions shown and any on their way.
    func clearSuggestions() {
        suggestionGeneration += 1
        suggestionsState = nil
        suggestionsRequest = nil
    }

    /// Waits `suggestionDelay` (a newer load, or cancelling the task, ends the wait), then asks the four groups at
    /// once. Only the latest load publishes, and only for its own request; nil clears. Suggestions already complete
    /// for `request` stay (Search's first page appearing again after a pushed page).
    func loadSuggestions(_ request: SuggestionRequest?, using api: ReefAPI) async {
        if let request, suggestionsRequest == request, suggestionsState?.pending.isEmpty == true {
            return
        }
        suggestionGeneration += 1
        let generation = suggestionGeneration
        guard let request, request.server == api.server else {
            suggestionsState = nil
            suggestionsRequest = nil
            return
        }
        do {
            try await sleeper.sleep(for: Self.suggestionDelay)
        } catch {
            return
        }
        guard generation == suggestionGeneration, !Task.isCancelled else { return }
        suggestionsRequest = request
        suggestionsState = SearchSuggestions()
        await withTaskGroup(of: SuggestionAnswer.self) { group in
            for kind in SearchSuggestions.Group.allCases {
                group.addTask { await Self.fetchSuggestions(kind, for: request, using: api) }
            }
            for await answer in group {
                guard generation == suggestionGeneration, !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                suggestionsState?.apply(answer, to: request.query)
            }
        }
    }

    private nonisolated static func fetchSuggestions(_ kind: SearchSuggestions.Group, for request: SuggestionRequest,
                                                     using api: ReefAPI) async -> SuggestionAnswer {
        // Suggestions never fail out loud: a group that can't be had is empty.
        switch kind {
        case .queries:
            return .queries((try? await api.suggestions(request.query)) ?? [])
        case .songs:
            return .songs((try? await api.search(request.query, source: request.source)) ?? [])
        case .catalog:
            return .catalog(try? await api.searchAll(request.query))
        case .saved:
            return .saved((try? await api.playlists()) ?? [])
        }
    }

    // MARK: - Lyrics

    /// Whether `request` also looks for songs by their words: three words or more, not a link, and a search for songs
    /// (any source's, or YouTube's All and Songs).
    static func searchesLyrics(_ request: SearchRequest) -> Bool {
        guard !request.isLink, lyricsWordCount(request.query) >= 3 else { return false }
        switch request.effectiveFilter {
        case nil, .all, .songs: return true
        case .videos, .albums, .artists, .playlists: return false
        }
    }

    /// Words as `/api/search/lyrics` counts them (it refuses fewer than three): NFKC-normalized, apostrophes dropped
    /// ("don't" is one word), then runs of letters, marks and numbers, split by anything else ("one-two-three" is
    /// three).
    static func lyricsWordCount(_ text: String) -> Int {
        var count = 0
        var inWord = false
        let normalized = text.precomposedStringWithCompatibilityMapping
        for scalar in normalized.unicodeScalars where !apostrophes.contains(scalar) {
            let isWordPart = switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark,
                 .decimalNumber, .letterNumber, .otherNumber: true
            default: false
            }
            if isWordPart, !inWord {
                count += 1
            }
            inWord = isWordPart
        }
        return count
    }

    /// The server's apostrophes: ASCII, left and right single quotes, modifier letter, grave accent and acute accent.
    private static let apostrophes: Set<Unicode.Scalar> = [
        "\u{27}", "\u{2018}", "\u{2019}", "\u{2BC}", "\u{60}", "\u{B4}",
    ]

    /// The lyrics section for `request` on `server`: nil when it searches no lyrics, loading until a lyrics search for
    /// exactly that has started. Songs the ordinary results already show are left out, so its songs wait for those
    /// results to settle (loaded or failed) instead of showing and then vanishing.
    func lyricsMatches(for request: SearchRequest, on server: ServerAddress) -> LoadState<[Track]>? {
        guard Self.searchesLyrics(request) else { return nil }
        guard lyricsServer == server, lyricsRequest == request else { return .loading }
        guard case .loaded(let tracks) = lyricsState else { return lyricsState }
        let ordinary = state(for: request, on: server)
        if ordinary == .loading {
            return .loading
        }
        var shown = Self.trackIDs(in: ordinary)
        return .loaded(tracks.filter { shown.insert($0.id).inserted })
    }

    /// Like `runSearch`, for the lyrics section: only the latest publishes, and only its own request's answer.
    func runLyricsSearch(_ request: SearchRequest, using api: ReefAPI) async {
        lyricsGeneration += 1
        let generation = lyricsGeneration
        lyricsServer = api.server
        lyricsRequest = request
        guard Self.searchesLyrics(request) else {
            lyricsState = .idle
            return
        }
        lyricsState = .loading
        let result: LoadState<[Track]>
        do {
            result = .loaded(try await api.searchLyrics(request.query, source: request.source))
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        guard generation == lyricsGeneration, !Task.isCancelled else { return }
        lyricsState = result
    }

    /// The songs ordinary results show, to keep them out of the lyrics section.
    private static func trackIDs(in state: LoadState<SearchResults>) -> Set<String> {
        guard case .loaded(let results) = state else { return [] }
        switch results {
        case .tracks(let tracks): return Set(tracks.map(\.id))
        case .link(let link): return Set(link.tracks.map(\.id))
        case .cards: return []
        case .all(let all): return Set((all.songs + all.videos + [all.top?.track].compactMap(\.self)).map(\.id))
        }
    }

    private static func fetch(_ request: SearchRequest, using api: ReefAPI) async throws -> SearchResults {
        let query = request.query
        if request.isLink {
            return .link(try await api.link(query))
        }
        switch request.effectiveFilter {
        case .all: return .all(try await api.searchAll(query))
        case .videos: return .tracks(try await api.searchVideos(query))
        case .albums, .artists, .playlists: return .cards(try await api.searchCards(query, filter: request.filter))
        case .songs, nil: return .tracks(try await api.search(query, source: request.source))
        }
    }
}

/// One suggestion group's answer.
enum SuggestionAnswer: Sendable {
    case queries([String])
    case songs([Track])
    case catalog(SearchAllResults?)
    case saved([PlaylistSummary])
}

extension SearchSuggestions {
    /// Takes one group's answer for the text `query`, at most `limit` of each kind.
    mutating func apply(_ answer: SuggestionAnswer, to query: String) {
        switch answer {
        case .queries(let texts):
            var seen: Set<String> = [query.lowercased()]
            queries = Array(texts.filter { seen.insert($0.lowercased()).inserted }.prefix(Self.limit))
            pending.remove(.queries)
        case .songs(let tracks):
            songs = Array(tracks.prefix(Self.limit))
            pending.remove(.songs)
        case .catalog(let results):
            // YouTube Music's fallback has songs only: no artists or playlists to suggest.
            artists = Array((results?.artists ?? []).filter { $0.route != nil }.prefix(Self.limit))
            publicPlaylists = Array((results?.playlists ?? []).filter { $0.route != nil }.prefix(Self.limit))
            pending.remove(.catalog)
        case .saved(let playlists):
            savedPlaylists = Array(playlists.filter { $0.name.localizedStandardContains(query) }.prefix(Self.limit))
            pending.remove(.saved)
        }
    }
}
