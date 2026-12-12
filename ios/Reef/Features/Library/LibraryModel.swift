import Foundation
import Observation

/// Kept and liked tracks and Navidrome's newest albums, for the app (one instance, shared by every tab, so a like
/// shows the same everywhere). The server is the authority: a like changes here only from the server's answer,
/// and a write that may or may not have happened reloads the list instead of being retried.
///
/// A confirmed like is newer than a liked-list read still on its way, so it is replayed onto that read's snapshot.
/// A server change starts a new epoch; nothing from an earlier one publishes, even when the same server comes back.
@MainActor
@Observable
final class LibraryModel {
    private(set) var kept: LoadState<[Track]> = .idle
    private(set) var liked: LoadState<[Track]> = .idle
    private(set) var recentAlbums: LoadState<[RecentAlbum]> = .idle
    /// Tracks with a like / unlike on its way to the server.
    private(set) var pendingLikes: Set<String> = []
    /// The kept song whose delete is on its way (one at a time).
    private(set) var pendingDelete: String?
    /// What the last failed write should tell the listener; the view clears it.
    var message: String?

    /// The server the state came from; another server's rows are never shown.
    private var stateServer: ServerAddress?
    /// Likes the server confirmed while the liked list wasn't loaded.
    private var confirmedLikes: [String: Bool] = [:]
    /// Songs whose kept copy this app deleted on `stateServer`: a list sent before says "kept", the server no longer.
    private var deletedKept: Set<String> = []
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var keptGeneration = 0
    @ObservationIgnored private var likedGeneration = 0
    @ObservationIgnored private var recentGeneration = 0
    @ObservationIgnored private var likeWrites = ConfirmedWrites<LikeWrite>()
    /// The write each pending track is waiting for; only that one ends it.
    @ObservationIgnored private var pendingTokens: [String: Int] = [:]
    @ObservationIgnored private var lastToken = 0
    /// Called with the ids a delete made unkept (the keeps' state follows).
    @ObservationIgnored var onKeptDeleted: (@MainActor (Set<String>, ServerAddress) -> Void)?

    /// A like or unlike the server confirmed.
    private struct LikeWrite {
        let track: Track
        let liked: Bool
    }

    func kept(on server: ServerAddress) -> LoadState<[Track]> {
        stateServer == server ? kept : .loading
    }

    func liked(on server: ServerAddress) -> LoadState<[Track]> {
        stateServer == server ? liked : .loading
    }

    func recentAlbums(on server: ServerAddress) -> LoadState<[RecentAlbum]> {
        stateServer == server ? recentAlbums : .loading
    }

    /// Whether `track` is liked on `server`: the server's latest word (its list or a confirmed write), else the
    /// flag the track came with.
    func isLiked(_ track: Track, on server: ServerAddress) -> Bool {
        guard stateServer == server else { return track.liked ?? false }
        if let confirmed = confirmedLikes[track.id] {
            return confirmed
        }
        if case .loaded(let tracks) = liked {
            return tracks.contains { $0.id == track.id }
        }
        return track.liked ?? false
    }

    /// Whether `track` is kept on `server`: the library's own songs always are; else the server's kept list, a delete
    /// this app made since the track's list was sent, then the flag the track came with.
    func isKept(_ track: Track, on server: ServerAddress) -> Bool {
        if track.sourceKey == "nd" {
            return true
        }
        guard stateServer == server else { return track.kept == true }
        if case .loaded(let tracks) = kept, tracks.contains(where: { $0.id == track.id }) {
            return true
        }
        if deletedKept.contains(track.id) {
            return false
        }
        return track.kept == true
    }

    /// Deletes `track`'s kept copy on the server (its audio file there; likes and playlists stay), as confirmed for
    /// `server`. Nothing is sent when the app's server isn't that one any more, or while another delete is on its way.
    /// The server's answer is what shows; a delete that may or may not have happened reloads the kept list. Playback
    /// is left alone. Returns whether the copy is gone.
    @discardableResult
    func deleteKept(_ track: Track, confirmedOn server: ServerAddress, using api: ReefAPI) async -> Bool {
        guard api.server == server else {
            message = "The server changed before you confirmed, so nothing was deleted."
            return false
        }
        guard !track.isPlaceholder, track.sourceKey != "nd", pendingDelete == nil else { return false }
        adopt(api.server)
        let epoch = self.epoch
        pendingDelete = track.id
        defer {
            if epoch == self.epoch, pendingDelete == track.id {
                pendingDelete = nil
            }
        }
        do {
            guard case .deleted(let deletion) = try await api.deleteKept(track.id) else {
                // The server's typed answer: it keeps no copy (deleted elsewhere). Show that.
                guard epoch == self.epoch else { return false }
                forgetKept([track.id], on: api.server)
                await reloadKept(using: api)
                return true
            }
            guard epoch == self.epoch else { return false }
            var gone: Set<String> = [deletion.id]
            if let from = deletion.upgradedFrom {
                gone.insert(from)
            }
            if deletion.stillKept {
                gone.remove(track.id)
            }
            forgetKept(gone, on: api.server)
            if let warning = deletion.warning {
                message = "“\(track.title)” was deleted from Android. \(warning)"
            }
        } catch {
            guard epoch == self.epoch else { return false }
            if (error as? ReefAPIError)?.status == 404 {
                // Not the route's own answer: most likely a server from before deleting existed. The copy stays.
                message = "Couldn't delete “\(track.title)” from Android. Reef on the server may need an update to "
                    + "delete downloads. Nothing was deleted."
                return false
            }
            message = "Couldn't delete “\(track.title)” from Android. \(ReefAPIError.message(for: error))"
            if ReefAPIError.isAmbiguous(error) {
                await reloadKept(using: api)
            }
            return false
        }
        await reloadKept(using: api)
        return true
    }

    private func forgetKept(_ ids: Set<String>, on server: ServerAddress) {
        deletedKept.formUnion(ids)
        if case .loaded(let tracks) = kept {
            kept = .loaded(tracks.filter { !ids.contains($0.id) })
        }
        onKeptDeleted?(ids, server)
    }

    /// Forgets everything (the server changed).
    func serverDidChange() {
        keptGeneration += 1
        likedGeneration += 1
        recentGeneration += 1
        stateServer = nil
        reset()
    }

    /// Kept and liked tracks. Only the latest load of each list publishes; a refresh on the same server keeps the
    /// rows it replaces until then.
    func load(using api: ReefAPI) async {
        keptGeneration += 1
        likedGeneration += 1
        let keptAt = keptGeneration
        let likedAt = likedGeneration
        adopt(api.server)
        let epoch = self.epoch
        let read = likeWrites.startRead()
        if case .loaded = kept {} else { kept = .loading }
        if case .loaded = liked {} else { liked = .loading }
        async let keptResult = Self.fetch(api.keptTracks)
        async let likedResult = Self.fetch(api.likedTracks)
        let (newKept, newLiked) = await (keptResult, likedResult)
        guard epoch == self.epoch else { return }
        let confirmed = likeWrites.finishRead(read)
        guard !Task.isCancelled else { return }
        if keptAt == keptGeneration {
            kept = newKept
        }
        if likedAt == likedGeneration {
            publishLiked(newLiked, replaying: confirmed)
        }
    }

    /// Only the kept list (a keep finished on the server).
    func reloadKept(using api: ReefAPI) async {
        keptGeneration += 1
        let generation = keptGeneration
        adopt(api.server)
        let epoch = self.epoch
        let result = await Self.fetch(api.keptTracks)
        guard epoch == self.epoch, generation == keptGeneration, !Task.isCancelled else { return }
        if case .failed = result, case .loaded = kept { return }
        kept = result
    }

    func loadRecentAlbums(using api: ReefAPI) async {
        recentGeneration += 1
        let generation = recentGeneration
        adopt(api.server)
        let epoch = self.epoch
        if case .loaded = recentAlbums {} else { recentAlbums = .loading }
        let result: LoadState<[RecentAlbum]>
        do {
            result = .loaded(try await api.recentAlbums())
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        guard epoch == self.epoch, generation == recentGeneration, !Task.isCancelled else { return }
        recentAlbums = result
    }

    /// Likes or unlikes on the server. The answer (the stored like, or 204 / 404 for "not liked") is what shows.
    /// A failure that may have happened anyway reloads the liked list; nothing is sent twice.
    func setLiked(_ isLiked: Bool, _ track: Track, using api: ReefAPI) async {
        guard !track.isPlaceholder, !pendingLikes.contains(track.id) else { return }
        adopt(api.server)
        let epoch = self.epoch
        lastToken += 1
        let token = lastToken
        pendingTokens[track.id] = token
        pendingLikes.insert(track.id)
        defer {
            // Not after a server change: another write of this track may be pending since.
            if epoch == self.epoch, pendingTokens[track.id] == token {
                pendingTokens[track.id] = nil
                pendingLikes.remove(track.id)
            }
        }
        do {
            if isLiked {
                let entry = try await api.like(track)
                guard epoch == self.epoch else { return }
                confirm(entry, liked: true)
            } else {
                try await api.unlike(track.id)
                guard epoch == self.epoch else { return }
                confirm(track, liked: false)
            }
        } catch ReefAPIError.httpStatus(404) where !isLiked {
            guard epoch == self.epoch else { return }
            confirm(track, liked: false)
        } catch {
            guard epoch == self.epoch else { return }
            let verb = isLiked ? "like" : "unlike"
            message = "Couldn't \(verb) “\(track.title)”. \(ReefAPIError.message(for: error))"
            if ReefAPIError.isAmbiguous(error) {
                await reloadLiked(using: api)
            }
        }
    }

    private func reloadLiked(using api: ReefAPI) async {
        likedGeneration += 1
        let generation = likedGeneration
        let epoch = self.epoch
        let read = likeWrites.startRead()
        let result = await Self.fetch(api.likedTracks)
        guard epoch == self.epoch else { return }
        let confirmed = likeWrites.finishRead(read)
        guard generation == likedGeneration else { return }
        // A failed reload keeps the rows it would have replaced (or ends a first load it overtook).
        if case .failed = result, liked.isLoaded { return }
        publishLiked(result, replaying: confirmed)
    }

    /// A liked-list read, with the likes confirmed while it was on its way replayed onto it.
    private func publishLiked(_ result: LoadState<[Track]>, replaying confirmed: [LikeWrite]) {
        guard case .loaded(let tracks) = result else {
            liked = result
            return
        }
        liked = .loaded(Self.replay(confirmed, onto: tracks))
        confirmedLikes = [:]
    }

    private func confirm(_ track: Track, liked isLiked: Bool) {
        let write = LikeWrite(track: track, liked: isLiked)
        likeWrites.record(write)
        guard case .loaded(let tracks) = liked else {
            confirmedLikes[track.id] = isLiked
            return
        }
        liked = .loaded(Self.replay([write], onto: tracks))
        confirmedLikes[track.id] = nil
    }

    private static func replay(_ writes: [LikeWrite], onto tracks: [Track]) -> [Track] {
        writes.reduce(into: tracks) { tracks, write in
            if write.liked {
                if let index = tracks.firstIndex(where: { $0.id == write.track.id }) {
                    tracks[index] = write.track
                } else {
                    tracks.insert(write.track, at: 0)
                }
            } else {
                tracks.removeAll { $0.id == write.track.id }
            }
        }
    }

    private func adopt(_ server: ServerAddress) {
        guard stateServer != server else { return }
        stateServer = server
        reset()
    }

    /// A new epoch: nothing on its way publishes or ends anything any more.
    private func reset() {
        epoch += 1
        kept = .idle
        liked = .idle
        recentAlbums = .idle
        pendingLikes = []
        pendingDelete = nil
        deletedKept = []
        confirmedLikes = [:]
        message = nil
        likeWrites.reset()
        pendingTokens = [:]
    }

    private static func fetch(_ request: @Sendable () async throws -> [Track]) async -> LoadState<[Track]> {
        do {
            return .loaded(try await request())
        } catch {
            return .failed(ReefAPIError.message(for: error))
        }
    }
}
