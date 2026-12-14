import Foundation

/// The Reef routes the native app uses, from `app.py`. Reads: health, home, sources, search (`/api/search`,
/// `/api/search/all`, `/api/search/lyrics`, `/api/suggest`, `/api/link`), album / artist / playlist / mood pages,
/// radio, kept tracks (`/api/history`), likes, local playlists, Navidrome's newest albums (`/api/library/recent`),
/// keeps (`/api/jobs`), settings, listens, hidden artists and "Not interested" songs (all read only), lyrics. Writes: likes, local playlists, keeps (`/api/download`,
/// `/api/download/batch`) and deleting a kept copy (`DELETE /api/history/<id>`), all on the server, never the phone,
/// placeholder matches (`/api/match`), listens and opt-in personalisation reports. The app no longer
/// calls the service connections below (`/api/connections`, retired). Audio streams from `/api/stream/<id>` (Range-capable, played by AVPlayer; nothing is
/// downloaded to the phone); art from `/api/art` and `/api/cover`.
///
/// Writes send no `Origin` / `Sec-Fetch-Site`, so `refuse_cross_site` lets them through like any non-browser client.
struct ReefAPI: Sendable {
    let server: ServerAddress
    let transport: any HTTPTransport

    func health() async throws -> ServerHealth {
        try await get("api/health")
    }

    // MARK: - Home and browsing

    func home() async throws -> HomeFeed {
        try await get("api/home")
    }

    func album(_ id: String) async throws -> AlbumPage {
        try await get("api/album/" + Self.segment(id))
    }

    func artist(_ id: String) async throws -> ArtistPage {
        try await get("api/artist/" + Self.segment(id))
    }

    func remotePlaylist(_ id: String) async throws -> RemotePlaylistPage {
        try await get("api/playlist/" + Self.segment(id))
    }

    func mood(_ params: String) async throws -> MoodPage {
        try await get("api/mood", query: ["params": params])
    }

    /// The radio mix of a YouTube track (seed usually first).
    func radio(_ trackID: String) async throws -> [Track] {
        try await get("api/radio/" + Self.segment(trackID))
    }

    // MARK: - Search

    /// The enabled sources this app knows; a source only a newer server has is left out (`SourceRow`).
    func sources() async throws -> [SourceInfo] {
        let rows: [SourceRow] = try await get("api/sources")
        return rows.compactMap(\.known)
    }

    /// Songs from one source; nil asks the server's default.
    func search(_ query: String, source: String? = nil) async throws -> [Track] {
        var parameters = ["q": query]
        parameters["src"] = source
        return try await get("api/search", query: parameters)
    }

    func searchAll(_ query: String) async throws -> SearchAllResults {
        try await get("api/search/all", query: ["q": query])
    }

    /// YouTube videos (`filter=videos`).
    func searchVideos(_ query: String) async throws -> [Track] {
        try await get("api/search", query: ["q": query, "filter": SearchFilter.videos.rawValue])
    }

    /// YouTube Music albums, artists or playlists.
    func searchCards(_ query: String, filter: SearchFilter) async throws -> [BrowseCard] {
        let known: [BrowseCard.KnownCard] = try await get("api/search", query: ["q": query, "filter": filter.rawValue])
        return known.compactMap(\.card)
    }

    func link(_ url: String) async throws -> LinkResult {
        try await get("api/link", query: ["url": url])
    }

    /// Search-box completions (`/api/suggest`): plain strings, an empty list when the server has none.
    func suggestions(_ query: String) async throws -> [String] {
        try await get("api/suggest", query: ["q": query])
    }

    /// Songs whose lyrics hold `query` (`/api/search/lyrics`), as one source's tracks; nil asks the server's default.
    func searchLyrics(_ query: String, source: String? = nil) async throws -> [Track] {
        var parameters = ["q": query]
        parameters["source"] = source
        return try await get("api/search/lyrics", query: parameters)
    }

    // MARK: - Service connections (retired: only the isolated tests call these; ios/DIRECT_PROVIDERS.md)

    /// The four provider services and their connection state; reading never connects.
    func connections() async throws -> [ProviderConnection] {
        try await connectionList().connections
    }

    /// The owner tapped Connect (or Sign In Again): the row, plus TIDAL's official sign-in page when one is pending.
    ///
    /// The only way this app asks a server to start a connection. First a fresh status read: the server must list
    /// exactly one row for `key`, marked `reef-direct-v1` and able to sign in. An older server (no marker), another
    /// service's row, a provider that needs setup, or a Connect cancelled or outdated meanwhile (`stillCurrent`, asked
    /// right before the POST) sends nothing more: the old server's Connect would itself contact the retired gateway.
    func startConnection(_ key: ProviderKey,
                         stillCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> ConnectionStart {
        let list = try await connectionList()
        guard !list.repeatedKeys.contains(key), let row = list.connections.first(where: { $0.key == key }) else {
            throw ConnectionRefusal.serverNeedsUpdate(key)
        }
        switch row.availability {
        case .needsServerUpdate:
            throw ConnectionRefusal.serverNeedsUpdate(key)
        case .unavailable:
            throw ConnectionRefusal.unavailable(key)
        case .setup(let text):
            throw ConnectionRefusal.setupRequired(key, text)
        case .connected:
            return ConnectionStart(connected: row)
        case .authorizable:
            break
        }
        guard row.canAuthorize else { throw ConnectionRefusal.unavailable(key) }
        try Task.checkCancellation()
        guard await stillCurrent() else { throw ConnectionRefusal.superseded }
        try Task.checkCancellation()
        let start: ConnectionStart = try await send("POST", "api/connections/\(key.rawValue)/connect")
        try Self.requireRow(start.connection, for: key)
        guard start.connection.isDirect else { throw ConnectionRefusal.serverNeedsUpdate(key) }
        if let page = start.authURL, let state = start.state,
           SessionGrant.verifiedAuthorizePage(page, state: state, for: key) == nil {
            throw ConnectionRefusal.unverifiedPage(key)
        }
        return start
    }

    /// Hands TIDAL's one-time authorization code to the server that started the sign-in, in the body only
    /// (exactly `{state, code}`).
    func completeConnection(_ key: ProviderKey, state: String, code: String) async throws -> ProviderConnection {
        guard key == .td, SessionGrant.isState(state), SessionGrant.isCode(code) else {
            throw ConnectionRefusal.unusableCallback(key)
        }
        let answer: ConnectionAnswer = try await send("POST", "api/connections/\(key.rawValue)/complete",
                                                      body: ["state": state, "code": code])
        try Self.requireRow(answer.connection, for: key)
        return answer.connection
    }

    /// Forgets the service's session on the server (Disconnect).
    func disconnect(_ key: ProviderKey) async throws -> ProviderConnection {
        let answer: ConnectionAnswer = try await send("DELETE", "api/connections/" + key.rawValue)
        try Self.requireRow(answer.connection, for: key)
        return answer.connection
    }

    /// Drops the sign-in whose callback carries `state`, and nothing else (Cancel, or TIDAL's error callback).
    func cancelPendingConnection(_ key: ProviderKey, state: String) async throws -> PendingCancelAnswer {
        let answer: PendingCancelAnswer = try await send("DELETE", "api/connections/\(key.rawValue)/pending",
                                                         body: ["state": state])
        try Self.requireRow(answer.connection, for: key)
        return answer
    }

    /// Always from the server, never a cached answer (even one the server said may be kept): an old status could let a
    /// Connect reach a server that no longer marks `reef-direct-v1`.
    private func connectionList() async throws -> ConnectionList {
        try await get("api/connections", fresh: true)
    }

    /// A route about one service answers with that service's row; another service's row is unreadable, never
    /// applied (it must not change, open or send anything for either service).
    private static func requireRow(_ connection: ProviderConnection, for key: ProviderKey) throws {
        guard connection.key == key else {
            throw ReefAPIError.decoding("The \(key.rawValue) route answered for \(connection.key.rawValue)")
        }
    }

    // MARK: - Library

    /// Every row is kept, though the server's history entries don't say so (`kept_at`, no `kept`): mark them, so a
    /// row plays its saved file first even before Navidrome has scanned it (no `nd_id`).
    func keptTracks() async throws -> [Track] {
        let rows: [Track] = try await get("api/history")
        return rows.map { row in
            row.kept == true ? row : Track(id: row.id, title: row.title, artist: row.artist, album: row.album,
                                           duration: row.duration, albumID: row.albumID, artists: row.artists,
                                           liked: row.liked, kept: true, libraryID: row.libraryID,
                                           explicit: row.explicit, matchKey: row.matchKey)
        }
    }

    func likedTracks() async throws -> [Track] {
        try await get("api/likes")
    }

    func recentAlbums() async throws -> [RecentAlbum] {
        try await get("api/library/recent")
    }

    /// Idempotent: liking a liked track answers the same entry.
    func like(_ track: Track) async throws -> Track {
        let response: LikeResponse = try await send("PUT", "api/likes/" + Self.segment(track.id), body: track)
        return response.entry
    }

    /// Answers `ReefAPIError` 404 when the track wasn't liked.
    func unlike(_ trackID: String) async throws {
        try await sendExpectingNoContent("DELETE", "api/likes/" + Self.segment(trackID))
    }

    // MARK: - Listening history (read only)

    /// The latest plays that count as listens, newest first, as logged: nothing the listener hid is left out.
    func recentListens(limit: Int) async throws -> ListeningHistory.Listens {
        try await get("api/listens", query: ["counted": "1", "limit": String(limit)])
    }

    func hiddenArtists() async throws -> [ListeningHistory.HiddenArtist] {
        try await get("api/blocklist")
    }

    /// Songs marked "Not interested" in the last month, whether or not their time is over.
    func dislikedSongs() async throws -> [ListeningHistory.DislikedSong] {
        try await get("api/dislikes")
    }

    // MARK: - Local playlists

    func playlists() async throws -> [PlaylistSummary] {
        try await get("api/playlists")
    }

    func playlist(_ id: String) async throws -> PlaylistDetail {
        try await get("api/playlists/" + Self.segment(id))
    }

    func createPlaylist(named name: String) async throws -> PlaylistDetail {
        try await send("POST", "api/playlists", body: ["name": name])
    }

    func renamePlaylist(_ id: String, to name: String) async throws -> PlaylistDetail {
        try await send("PATCH", "api/playlists/" + Self.segment(id), body: ["name": name])
    }

    func deletePlaylist(_ id: String) async throws {
        try await sendExpectingNoContent("DELETE", "api/playlists/" + Self.segment(id))
    }

    /// Appends the tracks (placeholders aren't sent: only an import makes those).
    func addTracks(_ tracks: [Track], to id: String) async throws -> PlaylistDetail {
        try await send("POST", "api/playlists/\(Self.segment(id))/tracks", body: AddTracksBody(tracks: tracks))
    }

    /// Removes the track at `index` only while `expectedID` is still there (409 otherwise).
    func removeTrack(at index: Int, expectedID: String, from id: String) async throws -> PlaylistDetail {
        try await send("DELETE", "api/playlists/\(Self.segment(id))/tracks/\(index)", query: ["id": expectedID])
    }

    func moveTrack(from source: Int, to destination: Int, in id: String) async throws -> PlaylistDetail {
        try await send("POST", "api/playlists/\(Self.segment(id))/move", body: MoveBody(from: source, to: destination))
    }

    // MARK: - Keeps (saved on the server, never on the phone)

    func keep(_ track: Track) async throws -> KeepOutcome {
        let body = KeepBody(id: track.id, title: track.title, channel: track.artist, duration: track.duration)
        let (data, response) = try await exchange("POST", "api/download", body: body)
        switch response.statusCode {
        case 200..<300:
            return .queued(try Self.decode(KeepJob.self, from: data))
        case 409:
            if let running = try? JSONDecoder().decode(KeepConflict.self, from: data), let job = running.job {
                return .alreadyKeeping(job)
            }
            if (try? JSONDecoder().decode(KeepConflict.self, from: data))?.entry == true {
                return .alreadyKept
            }
            throw Self.httpError(response.statusCode, data)
        default:
            throw Self.httpError(response.statusCode, data)
        }
    }

    /// The most songs one `/api/download/batch` takes (`app.BATCH_MAX`).
    static let keepBatchLimit = 100

    /// Keeps 1-`keepBatchLimit` songs at once; each goes through the same duplicate guard as a single keep. A queued
    /// keep for a song that wasn't sent makes the answer unreadable (nothing of it is applied).
    func keepBatch(_ tracks: [Track]) async throws -> KeepBatchAnswer {
        precondition((1...Self.keepBatchLimit).contains(tracks.count), "A keep batch holds 1-100 songs.")
        let body = KeepBatchBody(tracks: tracks.map { KeepBody(id: $0.id, title: $0.title, channel: $0.artist,
                                                               duration: $0.duration) })
        let answer: KeepBatchAnswer = try await send("POST", "api/download/batch", body: body)
        try Self.requireOutcomePerSong(answer, sent: tracks.map(\.id))
        return answer
    }

    /// The server answers each song it was sent exactly once: queued, or skipped as `kept` / `keeping` / `invalid`.
    /// Anything else (an outcome for a song not sent, a song answered twice or not at all, a nameless skip, a job twice,
    /// an unknown reason) makes the whole answer unreadable: none of it is applied.
    static func requireOutcomePerSong(_ answer: KeepBatchAnswer, sent: [String]) throws {
        var expected: [String: Int] = [:]
        for id in sent { expected[id, default: 0] += 1 }
        var answered: [String: Int] = [:]
        for job in answer.queued { answered[job.trackID, default: 0] += 1 }
        for skip in answer.skipped {
            guard let id = skip.id, ["kept", "keeping", "invalid"].contains(skip.reason) else {
                throw ReefAPIError.decoding("The batch skipped a song without saying which, or why")
            }
            answered[id, default: 0] += 1
        }
        guard answered == expected, Set(answer.queued.map(\.id)).count == answer.queued.count else {
            throw ReefAPIError.decoding("The batch didn't answer each song it was sent exactly once")
        }
    }

    func jobs() async throws -> [KeepJob] {
        try await get("api/jobs")
    }

    /// Deletes a kept song's copy on the server (its audio file and kept record; likes and playlists stay). Which
    /// file goes is the server's record's; the app sends only the id. An answer for another song is unreadable. Only
    /// the route's own typed 404 (`reason: "not_kept"`) says the server keeps no copy; any other 404 (a server from
    /// before the route, say) is an error like any other: the copy may well still be there.
    func deleteKept(_ trackID: String) async throws -> KeptDeletionOutcome {
        let (data, response) = try await exchange("DELETE", "api/history/" + Self.segment(trackID))
        switch response.statusCode {
        case 200..<300:
            let deletion = try Self.decode(KeptDeletion.self, from: data)
            guard deletion.id == trackID || deletion.upgradedFrom == trackID else {
                throw ReefAPIError.decoding("The delete answered for another song")
            }
            return .deleted(deletion)
        case 404 where (try? JSONDecoder().decode(DeleteRefusal.self, from: data))?.reason == "not_kept":
            return .notKept
        default:
            throw Self.httpError(response.statusCode, data)
        }
    }

    /// A refused delete's body: `{error, reason}`.
    private struct DeleteRefusal: Decodable {
        let error: String
        let reason: String
    }

    // MARK: - Playback

    /// The settings the player follows (library copies, personalisation). Read only.
    func playbackSettings() async throws -> PlaybackSettings {
        try await get("api/settings")
    }

    /// The song an import placeholder is. Answers `ReefAPIError` 404 when nothing matches.
    func match(_ placeholder: Track) async throws -> MatchResult {
        try await send("POST", "api/match", body: MatchBody(placeholder))
    }

    /// The track's lyrics, or nil when the server has none (404).
    func lyrics(for track: Track) async throws -> LyricsAnswer? {
        var hints: [String: String] = [:]
        hints["title"] = track.title.isEmpty ? nil : track.title
        hints["artist"] = track.artist.isEmpty ? nil : track.artist
        hints["album"] = track.album
        // Whole seconds; a duration no integer can hold (JSON allows 1e300) is left out rather than trapping.
        hints["duration"] = track.duration.flatMap { Int(exactly: $0.rounded()) }.map(String.init)
        let (data, response) = try await exchange("GET", "api/lyrics/" + Self.segment(track.id), query: hints)
        switch response.statusCode {
        case 200..<300:
            return try Self.decode(LyricsAnswer.self, from: data)
        case 404:
            return nil
        default:
            throw Self.httpError(response.statusCode, data)
        }
    }

    /// Records a play (an upsert keyed by id + `started_at`, so sending a longer report of the same play again is
    /// safe).
    func reportListen(_ report: ListenReport) async throws {
        try await sendExpectingNoContent("POST", "api/listens", body: report)
    }

    /// Opt-in personalisation: a YouTube track started playing (`/api/personal/play`).
    func reportPersonalPlay(_ trackID: String) async throws {
        try await sendExpectingNoContent("POST", "api/personal/play", body: ["id": trackID])
    }

    /// Opt-in personalisation heartbeat at `seconds` into the track (`/api/personal/progress`).
    func reportPersonalProgress(_ trackID: String, at seconds: Int) async throws {
        try await sendExpectingNoContent("POST", "api/personal/progress", body: PersonalProgressBody(id: trackID, t: seconds))
    }

    // MARK: - Spotify artwork

    /// Spotify's art for `identity` (`GET /api/artwork/spotify`): metadata only, the image is fetched like any
    /// cover. A match must be of the asked kind (and id, when one was sent); a malformed one is `noMatch`. A
    /// transport failure throws.
    func spotifyArtwork(for identity: ArtworkIdentity) async throws -> SpotifyArtworkAnswer {
        let (data, response) = try await exchange("GET", "api/artwork/spotify", query: identity.query)
        let code = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
        switch response.statusCode {
        case 200:
            guard let match = try? JSONDecoder().decode(SpotifyArtworkMatch.self, from: data),
                  match.kind == identity.kind, identity.spotifyID == nil || match.id == identity.spotifyID
            else { return .noMatch }
            return .match(match)
        case 400:
            return .noMatch
        case 404:
            // The route's own miss names itself; any other 404 is a server from before the route.
            return code == "no_match" ? .noMatch : .unsupported
        case 503:
            switch code {
            case "spotify_off": return .off
            case "busy": return .busy(retryAfter: Self.retryAfter(response))
            default: return .unavailable
            }
        default:
            return .unavailable
        }
    }

    /// `Retry-After` in whole seconds, 1-60 (5 when missing or not a number).
    private static func retryAfter(_ response: HTTPURLResponse) -> Int {
        let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        return min(max(seconds ?? 5, 1), 60)
    }

    // MARK: - Media URLs

    /// The audio URL of a track. `fresh` asks the server to drop its cached upstream URL and resolve again
    /// (the web player's recovery, `?fresh=<token>`); the first request with a new token evicts.
    /// `saved` (a kept song's own id, `?saved=`) asks for its saved file first and, when that's gone, its Navidrome
    /// copy before `trackID`; `skipSavedFile` (`&file=0`) leaves the file out after it didn't play. A server without
    /// this ignores both and streams `trackID`.
    func streamURL(for trackID: String, fresh: String? = nil, saved: String? = nil, skipSavedFile: Bool = false) -> URL {
        var query: [String: String] = [:]
        query["fresh"] = fresh
        if let saved {
            query["saved"] = saved
            if skipSavedFile {
                query["file"] = "0"
            }
        }
        return url("api/stream/" + Self.segment(trackID), query: query)
    }

    /// A track's cover (`/api/art/<id>?size=`, clamped 64-1000 by the server). Placeholders have none.
    func artworkURL(for trackID: String, size: Int) -> URL? {
        guard !TrackID.isPlaceholder(trackID) else { return nil }
        return url("api/art/" + Self.segment(trackID), query: ["size": String(size)])
    }

    /// A Navidrome album cover through Reef (`/api/cover/<id>?size=`); the client never talks to Navidrome.
    func coverURL(for coverID: String, size: Int) -> URL {
        url("api/cover/" + Self.segment(coverID), query: ["size": String(size)])
    }

    // MARK: - Plumbing

    private struct AddTracksBody: Encodable {
        let tracks: [Track]
    }

    /// `{title, artist, duration, album?, key?}`, as the web player sends it.
    private struct MatchBody: Encodable {
        let title: String
        let artist: String
        let duration: Double?
        let album: String?
        let key: String?

        init(_ track: Track) {
            title = track.title
            artist = track.artist
            duration = track.duration
            album = track.album
            key = track.matchKey
        }

        private enum CodingKeys: String, CodingKey {
            case title, artist, duration, album, key
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(title, forKey: .title)
            try container.encode(artist, forKey: .artist)
            try container.encode(duration, forKey: .duration)
            try container.encodeIfPresent(album, forKey: .album)
            try container.encodeIfPresent(key, forKey: .key)
        }
    }

    private struct PersonalProgressBody: Encodable {
        let id: String
        let t: Int
    }

    private struct MoveBody: Encodable {
        let from: Int
        let to: Int
    }

    private struct KeepBody: Encodable {
        let id: String
        let title: String
        let channel: String
        let duration: Double?
    }

    private struct KeepBatchBody: Encodable {
        let tracks: [KeepBody]
    }

    /// A 409 from `/api/download`: `{error, job}` (still keeping) or `{error, entry}` (already kept).
    private struct KeepConflict: Decodable {
        let job: KeepJob?
        let entry: Bool

        private enum CodingKeys: String, CodingKey {
            case job, entry
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            job = try container.decodeIfPresent(KeepJob.self, forKey: .job)
            entry = container.contains(.entry)
        }
    }

    private struct ErrorBody: Decodable {
        let error: String
        let hint: String?
    }

    /// Unreserved characters only, like the web app's `encodeURIComponent` (`nd:1` → `nd%3A1`).
    private static let segmentCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    private static func segment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: segmentCharacters) ?? value
    }

    private func url(_ encodedPath: String, query: [String: String] = [:]) -> URL {
        guard var components = URLComponents(url: server.baseURL, resolvingAgainstBaseURL: false) else {
            fatalError("A validated server address always has components.")
        }
        components.percentEncodedPath += "/" + encodedPath
        if !query.isEmpty {
            components.percentEncodedQuery = query.sorted { $0.key < $1.key }
                .map { "\($0.key)=\(Self.queryValue($0.value))" }
                .joined(separator: "&")
        }
        guard let url = components.url else {
            fatalError("Percent-encoded components always form a URL.")
        }
        return url
    }

    /// Form-safe: `+`, `&`, `=` and `#` are escaped too, so Flask reads the value back unchanged.
    private static func queryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: segmentCharacters) ?? value
    }

    /// `fresh` skips every cache, local and on the way: the request always reaches the server.
    private func get<Value: Decodable>(_ path: String, query: [String: String] = [:],
                                       fresh: Bool = false) async throws -> Value {
        try await send("GET", path, query: query, fresh: fresh)
    }

    private func send<Value: Decodable>(_ method: String, _ path: String, query: [String: String] = [:],
                                        body: (any Encodable & Sendable)? = nil,
                                        fresh: Bool = false) async throws -> Value {
        let (data, response) = try await exchange(method, path, query: query, body: body, fresh: fresh)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(response.statusCode, data)
        }
        return try Self.decode(Value.self, from: data)
    }

    private func sendExpectingNoContent(_ method: String, _ path: String,
                                        body: (any Encodable & Sendable)? = nil) async throws {
        let (data, response) = try await exchange(method, path, body: body)
        guard (200..<300).contains(response.statusCode) else {
            throw Self.httpError(response.statusCode, data)
        }
    }

    private func exchange(_ method: String, _ path: String, query: [String: String] = [:],
                          body: (any Encodable & Sendable)? = nil,
                          fresh: Bool = false) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url(path, query: query))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if fresh {
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return try await transport.data(for: request)
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch {
            throw ReefAPIError.decoding(String(describing: error))
        }
    }

    private static func httpError(_ status: Int, _ data: Data) -> ReefAPIError {
        // A service's typed error wins over the generic readings (a 401 here is the service's, not Reef's password).
        do {
            if let failure = try ProviderFailure.decodeIfTyped(data) {
                return .provider(status: status, failure)
            }
        } catch {
            return .decoding("A service error the app can't read")
        }
        if let body = try? JSONDecoder().decode(ErrorBody.self, from: data), !body.error.isEmpty {
            return .server(status: status, message: String(body.error.prefix(300)), hint: body.hint)
        }
        return .httpStatus(status)
    }
}
