#if DEBUG
import Foundation
import Synchronization

/// A throwaway Reef server for UI tests (`-ReefUITestFixtures`) and unit tests: canned pages plus likes, local
/// playlists, kept tracks and keeps that change like the real server's (`app.py`), and refuse what it refuses.
/// Every request is recorded, with its body, for assertions. Nothing touches the network or a real library.
///
/// Queries with special behavior: `slow` answers after 1.5 s, `broken` always fails with 502, `flaky` fails once.
/// New playlists too, by name: with `Slow` in it the answer takes six seconds, with `Refused` it is a 400, and with
/// `Lost` the playlist is made but the answer is a 502.
final class FixtureServer: Sendable {
    struct Request: Sendable, Equatable {
        let method: String
        let path: String
        let query: [String: String]
        let body: Data?

        /// The JSON object the client sent.
        var json: [String: Any]? {
            body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    struct Playlist: Sendable {
        var id: String
        var name: String
        var description = ""
        var tracks: [Track]
    }

    struct Job: Sendable {
        let id: String
        let track: Track
        var status: String
        var percent: Double
    }

    private struct State: Sendable {
        /// Nothing played, liked, kept or made yet: Home has only the provider's shelves.
        var isNewListener = false
        var likes: [Track] = Fixtures.likes
        var kept: [Track] = Fixtures.kept
        var playlists: [Playlist] = Fixtures.playlists
        var jobs: [Job] = []
        var requests: [Request] = []
        var nextID = 1
        var flakyFailed = false
        var flakyLyricsFailed = false
        /// Service connections (`connection_api.py`): state per key, the pending OAuth state per key.
        var connections: [String: String] = Fixtures.connectionStates
        var pendingStates: [String: String] = [:]
        var connectCount = 0
        /// `-ReefUITestDeleteFails`: the next kept-copy delete is refused (the server's I/O failed; nothing went).
        var failNextDelete = false
    }

    private let state = Mutex(State())
    private let homeDelay: Duration?

    init(failNextDelete: Bool = false, homeDelay: Duration? = nil, newListener: Bool = false) {
        self.homeDelay = homeDelay
        state.withLock { state in
            state.failNextDelete = failNextDelete
            guard newListener else { return }
            state.isNewListener = true
            state.likes = []
            state.kept = []
            state.playlists = []
        }
    }

    var requests: [Request] { state.withLock { $0.requests } }
    var likedIDs: [String] { state.withLock { $0.likes.map(\.id) } }
    var keptIDs: [String] { state.withLock { $0.kept.map(\.id) } }
    var playlists: [Playlist] { state.withLock { $0.playlists } }
    var jobs: [Job] { state.withLock { $0.jobs } }
    var connectionStates: [String: String] { state.withLock { $0.connections } }

    /// Changes the server behind the client's back (another device's edit).
    func edit(_ change: @Sendable (inout [Playlist]) -> Void) {
        state.withLock { change(&$0.playlists) }
    }

    func handle(_ request: URLRequest) async -> (status: Int, body: Data, contentType: String) {
        guard let url = request.url else { return (400, Data(), "text/plain") }
        let method = request.httpMethod ?? "GET"
        let fullPath = url.path(percentEncoded: false)
        // Only the part from `/api/` on: a server address may carry a path prefix.
        let path = fullPath.range(of: "/api/").map { String(fullPath[$0.lowerBound...]) } ?? fullPath
        let query = Dictionary(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .map { ($0.name, $0.value ?? "") } ?? [], uniquingKeysWith: { _, last in last })
        let recorded = Request(method: method, path: path, query: query, body: request.httpBody)
        state.withLock { $0.requests.append(recorded) }

        if path.hasPrefix("/api/art/") || path.hasPrefix("/api/cover/") || !path.hasPrefix("/api/") {
            return (200, Fixtures.drawsCovers ? Fixtures.cover(for: url.lastPathComponent) : Fixtures.png, "image/png")
        }
        if query["q"] == "slow" {
            try? await Task.sleep(for: .milliseconds(1500))
        }
        if path == "/api/home", let homeDelay {
            try? await Task.sleep(for: homeDelay)
        }
        if method == "POST", path == "/api/playlists", (recorded.json?["name"] as? String)?.contains("Slow") == true {
            try? await Task.sleep(for: .seconds(6))
        }
        let answer = state.withLock { state in
            Self.route(method, path, query: query, body: recorded.json, state: &state)
        }
        switch answer {
        case .json(let status, let object):
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return (status, data, "application/json")
        case .empty(let status):
            return (status, Data(), "text/plain")
        }
    }

    private enum Answer {
        case json(Int, Any)
        case empty(Int)

        static func ok(_ object: Any) -> Answer { .json(200, object) }
        /// `connection_api.error_response`.
        static func connectionError(_ status: Int, _ code: String, _ provider: String, reason: String = "") -> Answer {
            .json(status, ["error": "Fixture \(code)", "code": code, "provider": provider, "reason": reason,
                           "status": 0, "retry_after": 0, "retryable": false, "hint": "Try again."])
        }
        static func error(_ status: Int, _ message: String, hint: String? = nil) -> Answer {
            var body: [String: Any] = ["error": message]
            body["hint"] = hint
            return .json(status, body)
        }
    }

    // MARK: - Routes

    private static func route(_ method: String, _ path: String, query: [String: String], body: [String: Any]?,
                              state: inout State) -> Answer {
        let parts = path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        // parts[0] == "api"
        let q = query["q"] ?? ""
        let segments = Array(parts.dropFirst())
        let head = segments.first ?? ""
        let second = segments.count > 1 ? segments[1] : ""
        let third = segments.count > 2 ? segments[2] : ""
        let fourth = segments.count > 3 ? segments[3] : ""
        switch (method, head, segments.count) {
        case ("GET", "health", 1):
            return .ok(["reef": "ok", "sources": Fixtures.sources.compactMap { $0["key"] }])
        case ("GET", "sources", 1):
            return .ok(Fixtures.sources)
        case ("GET", "home", 1):
            return .ok(Fixtures.home(quick: Fixtures.searchSongs.map { wire($0, state) },
                                     replays: Fixtures.replays.map { wire($0, state) },
                                     older: Fixtures.olderFavorites.map { wire($0, state) },
                                     liked: state.likes.map { wire($0, state) },
                                     charts: Fixtures.remoteTracks.map { wire($0, state) }, own: !state.isNewListener))
        case ("GET", "listens", 1):
            return .ok(state.isNewListener ? [] : Fixtures.listens.map { wire($0, state) })
        case ("GET", "blocklist", 1):
            return .ok(Fixtures.hiddenArtists)
        case ("GET", "dislikes", 1):
            return .ok(Fixtures.dislikes)
        case ("GET", "search", 1):
            if q == "broken" {
                return .error(502, "YouTube didn't answer", hint: "Try again in a moment.")
            }
            if q == "flaky" && !state.flakyFailed {
                state.flakyFailed = true
                return .error(502, "The connection dropped", hint: "Try again.")
            }
            if q.isEmpty { return .ok([]) }
            switch query["filter"] ?? "songs" {
            case "videos": return .ok(Fixtures.videos.map { wire($0, state) })
            case "albums": return .ok([Fixtures.albumCard])
            case "artists": return .ok([Fixtures.artistCard])
            case "playlists": return .ok([Fixtures.playlistCard])
            case "songs": break
            default: return .error(400, "unknown filter")
            }
            switch query["src"] ?? "yt" {
            case "yt": return .ok(Fixtures.searchSongs.map { wire($0, state) })
            case "mc": return .ok(Fixtures.monochromeSongs.map { wire($0, state) })
            case "nd": return .ok(Fixtures.librarySongs.map { wire($0, state) })
            case "js": return .ok(Fixtures.jioSaavnSongs.map { wire($0, state) })
            case let key where Fixtures.catalogSongs[key] != nil:
                return .ok((Fixtures.catalogSongs[key] ?? []).map { wire($0, state) })
            case let key where Fixtures.allSourcesSongs[key] != nil:
                return .ok((Fixtures.allSourcesSongs[key] ?? []).map { wire($0, state) })
            default: return .error(400, "unknown source")
            }
        case ("GET", "search", 2) where second == "lyrics":
            if q.contains("broken") {
                return .error(502, "Lyrics search didn't answer", hint: "Try again in a moment.")
            }
            if q.contains("flaky") && !state.flakyLyricsFailed {
                state.flakyLyricsFailed = true
                return .error(502, "The connection dropped", hint: "Try again.")
            }
            return .ok(Fixtures.lyricsMatches.map { wire($0, state) })
        case ("GET", "suggest", 1):
            return .ok(q.isEmpty ? [] : ["\(q) remix", "\(q) live", "\(q) acoustic", "\(q) lyrics"])
        case ("GET", "search", 2) where second == "all":
            if q == "broken" {
                return .error(502, "YouTube Music didn't answer", hint: "Try again in a moment.")
            }
            if q == "flaky" && !state.flakyFailed {
                state.flakyFailed = true
                return .error(502, "The connection dropped", hint: "Try again.")
            }
            if q.isEmpty { return .ok(["top": NSNull(), "songs": [], "videos": [], "albums": [], "artists": [], "playlists": []]) }
            return .ok([
                "top": Fixtures.artistCard,
                "songs": Fixtures.searchSongs.map { wire($0, state) },
                "videos": Fixtures.videos.map { wire($0, state) },
                "albums": [Fixtures.albumCard],
                "artists": [Fixtures.artistCard],
                "playlists": [Fixtures.playlistCard],
            ])
        case ("GET", "link", 1):
            let link = query["url"] ?? ""
            if link.contains("list=") {
                return .ok(["kind": "playlist", "title": "Fixture Linked Playlist",
                            "tracks": Fixtures.remoteTracks.map { wire($0, state) }])
            }
            if link.contains("youtu") {
                return .ok(["kind": "track", "title": NSNull(), "list": NSNull(),
                            "tracks": [wire(Fixtures.searchSongs[0], state)]])
            }
            return .error(400, "Not a YouTube or YouTube Music link")
        case ("GET", "album", 2) where second == Fixtures.albumID:
            return .ok(Fixtures.album(tracks: Fixtures.albumTracks.map { wire($0, state) }))
        case ("GET", "artist", 2) where second == Fixtures.artistID:
            return .ok(Fixtures.artist(songs: Fixtures.searchSongs.map { wire($0, state) },
                                        videos: Fixtures.videos.map { wire($0, state) }))
        case ("GET", "playlist", 2) where [Fixtures.remotePlaylistID, Fixtures.chartsPlaylistID].contains(second):
            return .ok(["id": second, "title": "Fixture Waves", "author": "Reef Fixtures",
                        "thumb": "https://fixture.invalid/playlist.jpg",
                        "tracks": Fixtures.remoteTracks.map { wire($0, state) }])
        case ("GET", "mood", 1):
            guard query["params"] == Fixtures.moodParams else { return .error(400, "invalid params") }
            return .ok(["title": "Chill", "playlists": [
                ["id": Fixtures.remotePlaylistID, "title": "Fixture Waves", "subtitle": "Calm songs",
                 "thumb": "https://fixture.invalid/playlist.jpg"],
            ]])
        case ("GET", "radio", 2):
            let seed = second
            guard TrackID.canonical(seed) == seed, TrackID.sourceKey(seed) == "yt" else { return .empty(404) }
            var radio = Fixtures.radio
            if let replay = Fixtures.replays.first(where: { $0.id == seed }) { radio[0] = replay }
            return .ok(radio.map { wire($0, state) })
        case ("GET", "history", 1):
            return .ok(state.kept.map { wire($0, state) })
        case ("DELETE", "history", 2):
            // `app.api_history_delete`: the kept copy goes, with its finished keeps; likes and playlists stay.
            guard let id = TrackID.canonical(second), !TrackID.isPlaceholder(second) else {
                return .json(400, ["error": "invalid track id", "reason": "invalid"])
            }
            if state.failNextDelete {
                state.failNextDelete = false
                return .json(500, ["error": "Reef couldn't delete this song's file on the server. Nothing was deleted.",
                                   "reason": "io_error"])
            }
            guard state.kept.contains(where: { $0.id == id }) else {
                return .json(404, ["error": "This song isn't kept on the server.", "reason": "not_kept"])
            }
            if state.jobs.contains(where: { $0.track.id == id && ["queued", "downloading"].contains($0.status) }) {
                return .json(409, ["error": "This song is being saved on the server right now.",
                                   "reason": "keep_active"])
            }
            state.kept.removeAll { $0.id == id }
            state.jobs.removeAll { $0.track.id == id }
            return .ok(["deleted": true, "id": id, "upgraded_from": NSNull(), "media_missing": false,
                        "rescanned": true, "still_kept": false, "warning": NSNull()])
        case ("GET", "likes", 1):
            return .ok(state.likes.map { wire($0, state) })
        case ("GET", "library", 2) where second == "recent":
            return .ok(Fixtures.recentAlbums)
        case ("PUT", "likes", 2):
            let id = second
            guard let canonical = TrackID.canonical(id) else { return .empty(404) }
            guard let body, (body["id"] as? String).flatMap(TrackID.canonical) ?? canonical == canonical,
                  let track = cleanTrack(body, id: canonical) else {
                return .error(400, "body id doesn't match the URL")
            }
            if let index = state.likes.firstIndex(where: { $0.id == canonical }) {
                state.likes[index] = track
                return .ok(["entry": wire(track, state), "created": false])
            }
            state.likes.insert(track, at: 0)
            return .json(201, ["entry": wire(track, state), "created": true])
        case ("DELETE", "likes", 2):
            let id = second
            guard let canonical = TrackID.canonical(id), state.likes.contains(where: { $0.id == canonical }) else {
                return .empty(404)
            }
            state.likes.removeAll { $0.id == canonical }
            return .empty(204)
        case ("GET", "playlists", 1):
            return .ok(state.playlists.map { summary($0) })
        case ("POST", "playlists", 1):
            guard let name = (body?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else {
                return .error(400, "name is required")
            }
            if name.contains("Refused") { return .error(400, "That name can't be used") }
            let id = String(format: "%08x", 0xf1000000 + state.nextID)
            state.nextID += 1
            let playlist = Playlist(id: id, name: String(name.prefix(100)), tracks: [])
            state.playlists.insert(playlist, at: 0)
            if name.contains("Lost") { return .error(502, "The connection dropped") }
            return .json(201, detail(playlist, state))
        case ("GET", "playlists", 2):
            let id = second
            guard let playlist = state.playlists.first(where: { $0.id == id }) else { return .empty(404) }
            return .ok(detail(playlist, state))
        case ("PATCH", "playlists", 2):
            let id = second
            guard let body else { return .error(400, "send a JSON object") }
            if let unknown = Set(body.keys).subtracting(["name", "description", "pinned"]).sorted().first {
                return .error(400, "unknown field: \(unknown)")
            }
            guard let index = state.playlists.firstIndex(where: { $0.id == id }) else { return .empty(404) }
            if body.keys.contains("name") {
                guard let name = (body["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { return .error(400, "name is required") }
                state.playlists[index].name = String(name.prefix(100))
            }
            return .ok(detail(state.playlists[index], state))
        case ("DELETE", "playlists", 2):
            let id = second
            guard state.playlists.contains(where: { $0.id == id }) else { return .empty(404) }
            state.playlists.removeAll { $0.id == id }
            return .empty(204)
        case ("POST", "playlists", 3) where third == "tracks":
            let id = second
            guard let raw = body?["tracks"] as? [Any] else { return .error(400, "tracks must be a list") }
            guard let index = state.playlists.firstIndex(where: { $0.id == id }) else { return .empty(404) }
            let tracks = raw.compactMap { ($0 as? [String: Any]).flatMap { cleanTrack($0, id: nil) } }
            state.playlists[index].tracks += tracks
            var answer = detail(state.playlists[index], state)
            answer["added"] = tracks.count
            answer["skipped"] = raw.count - tracks.count
            return .ok(answer)
        case ("DELETE", "playlists", 4) where third == "tracks":
            let id = second
            let rawIndex = fourth
            guard let position = Int(rawIndex),
                  let index = state.playlists.firstIndex(where: { $0.id == id }),
                  state.playlists[index].tracks.indices.contains(position) else { return .empty(404) }
            if let expected = query["id"], !expected.isEmpty, state.playlists[index].tracks[position].id != expected {
                return .error(409, "the playlist changed; reload it")
            }
            state.playlists[index].tracks.remove(at: position)
            return .ok(detail(state.playlists[index], state))
        case ("POST", "playlists", 3) where third == "move":
            let id = second
            guard let from = body?["from"] as? Int, let to = body?["to"] as? Int,
                  !isJSONBool(body?["from"]), !isJSONBool(body?["to"]) else {
                return .error(400, "from and to must be track indexes")
            }
            guard let index = state.playlists.firstIndex(where: { $0.id == id }) else { return .empty(404) }
            let count = state.playlists[index].tracks.count
            guard (0..<count).contains(from), (0..<count).contains(to) else {
                return .error(400, "index out of range")
            }
            state.playlists[index].tracks.insert(state.playlists[index].tracks.remove(at: from), at: to)
            return .ok(detail(state.playlists[index], state))
        case ("POST", "download", 1):
            guard let body, let id = (body["id"] as? String).flatMap(TrackID.canonical),
                  let track = cleanTrack(body, id: id) else {
                return .error(400, "invalid track id")
            }
            if TrackID.sourceKey(id) == "nd" {
                return .error(400, "Library tracks are already in your library")
            }
            if let name = SourceInfo.catalogNames[TrackID.sourceKey(id)] {
                return .error(400, "\(name) songs can't be kept: they play as a matched recording")
            }
            if let entry = state.kept.first(where: { $0.id == id }) {
                return .json(409, ["error": "Already in your library", "entry": wire(entry, state)])
            }
            if let running = state.jobs.first(where: { $0.track.id == id && ["queued", "downloading"].contains($0.status) }) {
                return .json(409, ["error": "Already keeping", "job": wire(running)])
            }
            let job = Job(id: String(format: "job%05d", state.nextID), track: track, status: "queued", percent: 0)
            state.nextID += 1
            state.jobs.insert(job, at: 0)
            return .json(202, wire(job))
        case ("POST", "download", 2) where second == "batch":
            // `app.api_download_batch`: each song through the same guard as a single keep.
            guard let items = body?["tracks"] as? [Any], !items.isEmpty else {
                return .error(400, "tracks must be a non-empty list")
            }
            guard items.count <= 100 else { return .error(400, "at most 100 tracks per batch") }
            var queued: [[String: Any]] = []
            var skipped: [[String: Any]] = []
            for item in items {
                guard let raw = item as? [String: Any], let id = (raw["id"] as? String).flatMap(TrackID.canonical),
                      let track = cleanTrack(raw, id: id),
                      TrackID.sourceKey(id) != "nd", SourceInfo.catalogNames[TrackID.sourceKey(id)] == nil else {
                    skipped.append(["id": (item as? [String: Any])?["id"] ?? NSNull(), "reason": "invalid"])
                    continue
                }
                if state.kept.contains(where: { $0.id == id }) {
                    skipped.append(["id": id, "reason": "kept"])
                } else if state.jobs.contains(where: { $0.track.id == id && ["queued", "downloading"].contains($0.status) }) {
                    skipped.append(["id": id, "reason": "keeping"])
                } else {
                    let job = Job(id: String(format: "job%05d", state.nextID), track: track, status: "queued", percent: 0)
                    state.nextID += 1
                    state.jobs.insert(job, at: 0)
                    queued.append(wire(job))
                }
            }
            return .json(202, ["queued": queued, "skipped": skipped])
        case ("GET", "settings", 1):
            let values: [String: Any] = ["prefer_library": true, "yt_personalize": false, "ytmusic": true,
                                         "autoplay_radio": true]
            let body: [String: Any] = ["values": values, "schema": [Any]()]
            return .ok(Fixtures.isOlderServer ? body : body.merging(["library": ["enabled": true]]) { $1 })
        case ("POST", "match", 1):
            guard let title = body?["title"] as? String, !title.isEmpty else {
                return .error(400, "title is required (artist and album must be text)")
            }
            let key = (body?["key"] as? String) ?? "fixture:\(title.lowercased())"
            guard title == Fixtures.matched.title else {
                return .json(404, ["error": "No match found", "key": key])
            }
            return .ok(["track": wire(Fixtures.matched, state), "score": 0.93, "key": key, "manual": false,
                        "cached": false])
        case ("GET", "lyrics", 2):
            guard let lyrics = Fixtures.lyrics(for: second) else {
                return .json(404, ["error": "No lyrics found", "offset_ms": 0])
            }
            return .ok(lyrics)
        case ("POST", "listens", 1):
            guard let body, (body["id"] as? String).flatMap(TrackID.canonical) != nil,
                  body["played_s"] is NSNumber else {
                return .error(400, "invalid track id")
            }
            return .json(201, ["entry": body, "created": true])
        case ("POST", "personal", 2) where ["play", "progress"].contains(second):
            return .ok(["queued": false, "reason": "off"])
        case ("GET", "jobs", 1):
            // Each read moves every running keep one step: queued → downloading 50% → done (and kept).
            for index in state.jobs.indices {
                switch state.jobs[index].status {
                case "queued":
                    state.jobs[index].status = "downloading"
                    state.jobs[index].percent = 50
                case "downloading":
                    state.jobs[index].status = "done"
                    state.jobs[index].percent = 100
                    state.kept.insert(state.jobs[index].track, at: 0)
                default:
                    break
                }
            }
            return .ok(state.jobs.map { wire($0) })
        case ("GET", "connections", 1):
            return .ok(["connections": ProviderKey.allCases.map { connectionRow($0, state) }])
        case ("POST", "connections", 3) where third == "connect":
            guard let key = ProviderKey(rawValue: second) else { return .connectionError(404, "unknown_provider", "") }
            // Only TIDAL signs in; the others answer with their setup, as the real server does.
            guard key == .td else {
                return .connectionError(409, "connection_required", second, reason: "setup_required")
            }
            if state.connections[second] == "connected" {
                return .ok(["connection": connectionRow(key, state)])
            }
            state.connectCount += 1
            let pending = Self.oauthState(state.connectCount)
            state.pendingStates[second] = pending
            state.connections[second] = "pending"
            return .ok(["connection": connectionRow(key, state), "auth_url": Self.authorizePage(state: pending),
                        "state": pending])
        case ("POST", "connections", 3) where third == "complete":
            guard let key = ProviderKey(rawValue: second) else { return .connectionError(404, "unknown_provider", "") }
            guard key == .td, let sent = body?["state"] as? String, let code = body?["code"] as? String,
                  !code.isEmpty, body?.count == 2
            else { return .connectionError(400, "bad_request", second) }
            guard let pending = state.pendingStates[second] else {
                return .connectionError(409, "pending_state", second, reason: "no_pending")
            }
            guard sent == pending else { return .connectionError(409, "pending_state", second, reason: "state_mismatch") }
            state.pendingStates[second] = nil
            state.connections[second] = "connected"
            return .ok(["connection": connectionRow(key, state)])
        case ("DELETE", "connections", 2):
            guard let key = ProviderKey(rawValue: second) else { return .connectionError(404, "unknown_provider", "") }
            state.pendingStates[second] = nil
            state.connections[second] = "not_connected"
            return .ok(["connection": connectionRow(key, state)])
        case ("DELETE", "connections", 3) where third == "pending":
            guard let key = ProviderKey(rawValue: second) else { return .connectionError(404, "unknown_provider", "") }
            guard let sent = body?["state"] as? String, body?.count == 1 else {
                return .connectionError(400, "bad_request", second)
            }
            let cancelled = state.pendingStates[second] == sent
            if cancelled {
                state.pendingStates[second] = nil
                state.connections[second] = "not_connected"
            }
            return .ok(["connection": connectionRow(key, state), "cancelled": cancelled])
        default:
            return .empty(404)
        }
    }

    // MARK: - Wire format

    /// A direct server's row: marked `reef-direct-v1`; TIDAL linked only when connected and its playback still
    /// unverified; the other three with the setup they need on the server.
    private static func connectionRow(_ key: ProviderKey, _ state: State) -> [String: Any] {
        let current = state.connections[key.rawValue] ?? "not_connected"
        var row: [String: Any] = [
            "key": key.rawValue, "name": key.name, "state": current, "connected": current == "connected",
            "expires_at": current == "connected" ? "2026-11-22T12:00:00Z" : "",
            "pending_expires_at": current == "pending" ? "2099-01-01T00:00:00Z" : "",
            "connection_service": ProviderConnection.directService,
            "authorization": key == .td && current == "connected" ? "linked" : "none",
        ]
        if key == .td {
            row["playback"] = "unverified"
        } else {
            let reason = ["am": "approved_access_required", "dz": "contract_required", "qb": "issued_keys_required"]
            row["setup"] = ["reason": reason[key.rawValue] ?? "setup_required", "catalog": true, "full_audio": false,
                            "message": "Fixture setup message", "hint": "https://example.com/never-opened"]
        }
        return row
    }

    /// The `n`th pending OAuth state: 43 base64url characters, like the server's.
    static func oauthState(_ n: Int) -> String {
        "fixtureState\(1000 + n)".padding(toLength: 43, withPad: "A", startingAt: 0)
    }

    /// TIDAL's official authorize page as the server builds it (`SessionGrant.verifiedAuthorizePage` accepts it).
    static func authorizePage(state: String) -> String {
        SessionGrant.authorizePrefix + "response_type=code&client_id=reefFixtureClient01"
            + "&redirect_uri=reef%3A%2F%2Fprovider-oauth%2Ftd&scope=user.read+playback&code_challenge_method=S256"
            + "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&state=" + state
    }

    /// `true` / `false` in a parsed body (which `as? Int` would also accept, like Python's bool-is-int).
    private static func isJSONBool(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// `store.clean_track` of a request body: nil without a valid id.
    private static func cleanTrack(_ raw: [String: Any], id: String?) -> Track? {
        guard let canonical = id ?? (raw["id"] as? String).flatMap(TrackID.canonical) else { return nil }
        var object = raw
        object["id"] = canonical
        object.removeValue(forKey: "liked")
        object.removeValue(forKey: "kept")
        object.removeValue(forKey: "nd_id")
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? JSONDecoder().decode(Track.self, from: data)
    }

    /// A track as the server lists it: its stored fields plus `kept` / `liked` (`_mark_kept`).
    private static func wire(_ track: Track, _ state: State) -> [String: Any] {
        var object = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(track))) as? [String: Any] ?? [:]
        object["source"] = track.sourceKey
        object["liked"] = state.likes.contains { $0.id == track.id }
        object["kept"] = track.sourceKey == "nd" || state.kept.contains { $0.id == track.id }
        if track.isPlaceholder {
            object["q"] = true
            object["artist"] = track.artist
            object["key"] = track.matchKey
        }
        return object
    }

    private static func wire(_ job: Job) -> [String: Any] {
        ["id": job.id, "video_id": job.track.id, "source": job.track.sourceKey, "title": job.track.title,
         "channel": job.track.artist, "status": job.status, "percent": job.percent, "error": NSNull(),
         "hint": NSNull(), "created": 0]
    }

    private static func summary(_ playlist: Playlist) -> [String: Any] {
        var row: [String: Any] = [
            "id": playlist.id, "name": playlist.name, "description": playlist.description, "pinned": false,
            "count": playlist.tracks.count,
            "duration": Int(playlist.tracks.reduce(0) { $0 + ($1.duration ?? 0) }),
            "cover_id": playlist.tracks.first { !$0.isPlaceholder }?.id ?? NSNull(),
        ]
        let unmatched = playlist.tracks.count(where: \.isPlaceholder)
        if unmatched > 0 {
            row["unmatched"] = unmatched
        }
        return row
    }

    private static func detail(_ playlist: Playlist, _ state: State) -> [String: Any] {
        ["id": playlist.id, "name": playlist.name, "description": playlist.description, "pinned": false,
         "tracks": playlist.tracks.map { wire($0, state) }]
    }
}

/// Answers every request from a `FixtureServer`.
struct FixtureTransport: HTTPTransport {
    let server: FixtureServer

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw ReefAPIError.notHTTP }
        let answer = await server.handle(request)
        guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": answer.contentType]) else {
            fatalError("A fixture response always has a valid status.")
        }
        return (answer.body, response)
    }
}
#endif
