import Foundation
import Observation

/// What the listener played lately (`GET /api/listens`) with what they asked not to see. The log holds everything, so the
/// hidden artists and "Not interested" songs the server leaves out of its shelves are left out here. Kept in memory only.
struct ListeningHistory: Equatable, Sendable {
    /// How many plays are asked for.
    static let limit = 50

    /// An artist the listener hid (`GET /api/blocklist`).
    struct HiddenArtist: Decodable, Equatable, Sendable {
        let id: String?
        let name: String
    }

    /// A song marked "Not interested" (`GET /api/dislikes`), out of sight until then.
    struct DislikedSong: Decodable, Equatable, Sendable {
        let id: String
        let until: Double?
    }

    /// The log's rows; one this app can't read (an id from another time) is left out alone.
    struct Listens: Decodable, Equatable, Sendable {
        let tracks: [Track]

        private struct Row: Decodable {
            let track: Track?

            init(from decoder: any Decoder) throws {
                track = try? Track(from: decoder)
            }
        }

        init(tracks: [Track]) {
            self.tracks = tracks
        }

        init(from decoder: any Decoder) throws {
            tracks = try decoder.singleValueContainer().decode([Row].self).compactMap(\.track)
        }
    }

    /// Newest first, a song as often as it was played.
    let listens: Listens
    let hidden: [HiddenArtist]
    let disliked: [DislikedSong]

    /// The songs to show: each once, newest first, as Home plays them (`HomeFeed.playable`).
    func songs(in feed: HomeFeed, now: Date = .now, isKept: (Track) -> Bool) -> [Track] {
        let hiddenIDs = Set(hidden.compactMap(\.id))
        let hiddenNames = Set(hidden.map(\.name.nameKey).filter { !$0.isEmpty })
        func isHidden(_ track: Track) -> Bool {
            let credits = track.artists.isEmpty ? [ArtistCredit(name: track.artist)] : track.artists
            return credits.contains { credit in
                credit.id.map(hiddenIDs.contains) == true || hiddenNames.contains(credit.name.nameKey)
            }
        }
        // A mark may be on the song itself or on the YouTube song it plays as.
        let marked = disliked.filter { ($0.until ?? .infinity) > now.timeIntervalSince1970 }.map(\.id)
        // A second listen may carry only the uploader's name. Check all credits before deduplicating.
        let restricted = marked + listens.tracks.filter(isHidden).map(\.id)
        let unwanted = Set(restricted + restricted.compactMap { feed.links?[$0] })
        var seen = Set<String>()
        return listens.tracks.compactMap { track in
            guard !track.isPlaceholder, !unwanted.contains(track.id),
                  let played = feed.playable([track], isKept: isKept).first, !unwanted.contains(played.id),
                  seen.insert(played.id).inserted else { return nil }
            return played
        }
    }
}

/// Loads the history for Home's Recents, beside the feed and never in its way. Any of the three answers missing, or
/// another server: there is no history to show.
@MainActor
@Observable
final class HomeHistoryModel {
    private var state: LoadState<ListeningHistory> = .idle
    private var stateServer: ServerAddress?
    @ObservationIgnored private var request: (server: ServerAddress, task: Task<Void, Never>)?

    func history(on server: ServerAddress) -> LoadState<ListeningHistory> {
        stateServer == server ? state : .loading
    }

    /// Asks again, showing what there is until the answer; one request at a time per server.
    @discardableResult
    func load(using api: ReefAPI) -> Task<Void, Never> {
        if let request, request.server == api.server { return request.task }
        request?.task.cancel()
        if stateServer != api.server {
            stateServer = api.server
            state = .loading
        }
        let task = Task {
            let result = await Self.fetch(api)
            guard !Task.isCancelled, stateServer == api.server else { return }
            request = nil
            state = result
        }
        request = (api.server, task)
        return task
    }

    private static func fetch(_ api: ReefAPI) async -> LoadState<ListeningHistory> {
        do {
            async let listens = api.recentListens(limit: ListeningHistory.limit)
            async let hidden = api.hiddenArtists()
            async let disliked = api.dislikedSongs()
            return .loaded(ListeningHistory(listens: try await listens, hidden: try await hidden,
                                            disliked: try await disliked))
        } catch {
            return .failed(ReefAPIError.message(for: error))
        }
    }
}
