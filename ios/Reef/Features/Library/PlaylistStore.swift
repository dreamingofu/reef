import Foundation
import Observation

/// The server's local playlists, for the app (one instance: the Library list, a playlist's page and the "Add to
/// Playlist" sheet show the same state).
///
/// Every write names the server and playlist it was made for and publishes the server's answer only while both
/// are still current. One write per playlist at a time. A write that may or may not have happened (no answer, a
/// 5xx, an unreadable answer) is never sent again: the playlist is reloaded from the server and the listener is
/// told. Removing a row sends the id expected at that index (`?id=`), so a list changed elsewhere refuses (409).
///
/// A confirmed write is newer than any read still on its way: a playlist read is dropped, and the list read gets
/// the write replayed onto its snapshot (so the list never goes back, and a first load still ends). A server
/// change starts a new epoch; nothing from an earlier one publishes, even when the same server comes back.
@MainActor
@Observable
final class PlaylistStore {
    private(set) var summaries: LoadState<[PlaylistSummary]> = .idle
    private(set) var details: [String: LoadState<PlaylistDetail>] = [:]
    /// Playlists with a write on its way.
    private(set) var busy: Set<String> = []
    /// Creating a playlist.
    private(set) var isCreating = false
    /// What the last failed (or overtaken) write should tell the listener; the view clears it.
    var message: String?

    private var stateServer: ServerAddress?
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var listGeneration = 0
    @ObservationIgnored private var detailGenerations: [String: Int] = [:]
    @ObservationIgnored private var listWrites = ConfirmedWrites<ListWrite>()
    /// The write each busy playlist is waiting for, and the create on its way; only that one ends it.
    @ObservationIgnored private var writeTokens: [String: Int] = [:]
    @ObservationIgnored private var createToken: Int?
    @ObservationIgnored private var lastToken = 0

    /// One confirmed change to the list.
    private enum ListWrite {
        case upsert(PlaylistSummary)
        case remove(String)
    }

    /// A write on its way: its playlist, its token and the epoch it was sent in.
    private struct WriteTicket {
        let id: String
        let token: Int
        let epoch: Int
    }

    func summaries(on server: ServerAddress) -> LoadState<[PlaylistSummary]> {
        stateServer == server ? summaries : .loading
    }

    func detail(_ id: String, on server: ServerAddress) -> LoadState<PlaylistDetail> {
        stateServer == server ? details[id] ?? .loading : .loading
    }

    func serverDidChange() {
        listGeneration += 1
        detailGenerations = [:]
        stateServer = nil
        reset()
    }

    // MARK: - Reads

    func loadList(using api: ReefAPI) async {
        listGeneration += 1
        let generation = listGeneration
        adopt(api.server)
        let epoch = self.epoch
        let read = listWrites.startRead()
        if case .loaded = summaries {} else { summaries = .loading }
        let result: LoadState<[PlaylistSummary]>
        do {
            result = .loaded(try await api.playlists())
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        guard epoch == self.epoch else { return }
        let confirmed = listWrites.finishRead(read)
        guard generation == listGeneration, !Task.isCancelled else { return }
        switch result {
        case .loaded(let rows):
            // Writes confirmed while this read was on its way may be missing from it.
            summaries = .loaded(Self.replay(confirmed, onto: rows))
        case .failed where summaries.isLoaded:
            break
        default:
            summaries = result
        }
    }

    func loadDetail(_ id: String, using api: ReefAPI) async {
        let generation = bumpDetail(id)
        adopt(api.server)
        let epoch = self.epoch
        if case .loaded = details[id] {} else { details[id] = .loading }
        let result: LoadState<PlaylistDetail>
        do {
            let detail = try await api.playlist(id)
            result = detail.id == id ? .loaded(detail) : .failed(Self.wrongPlaylist)
        } catch let error as ReefAPIError where error.status == 404 {
            result = .failed("This playlist isn't on the server any more.")
        } catch {
            result = .failed(ReefAPIError.message(for: error))
        }
        // A write confirmed since this read started bumped the generation: its answer is newer.
        guard epoch == self.epoch, detailGenerations[id] == generation, !Task.isCancelled else { return }
        details[id] = result
    }

    // MARK: - Writes

    /// Creates a playlist; returns it once the server has.
    func create(named rawName: String, using api: ReefAPI) async -> PlaylistDetail? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !isCreating else { return nil }
        adopt(api.server)
        let epoch = self.epoch
        let token = nextToken()
        createToken = token
        isCreating = true
        defer {
            if createToken == token {
                createToken = nil
                isCreating = false
            }
        }
        do {
            let detail = try await api.createPlaylist(named: name)
            guard epoch == self.epoch else { return nil }
            publish(detail)
            return detail
        } catch {
            guard epoch == self.epoch else { return nil }
            let failure = "Couldn't create “\(name)”. \(ReefAPIError.message(for: error))"
            guard ReefAPIError.isAmbiguous(error) else {
                message = failure
                return nil
            }
            // It may exist now: show what the server has rather than sending it again.
            message = failure + " It may have been created anyway: look in Your Library before trying again."
            await loadList(using: api)
            return nil
        }
    }

    func rename(_ id: String, to rawName: String, using api: ReefAPI) async {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        await write(id, using: api, failure: "Couldn't rename the playlist.") {
            try await api.renamePlaylist(id, to: name)
        }
    }

    /// Returns whether the playlist is gone from the server.
    func delete(_ id: String, using api: ReefAPI) async -> Bool {
        guard let ticket = beginWrite(id, using: api) else { return false }
        defer { endWrite(ticket) }
        do {
            try await api.deletePlaylist(id)
        } catch let error as ReefAPIError where error.status == 404 {
            // Already deleted (elsewhere): the server's answer is the same.
        } catch {
            guard ticket.epoch == epoch else { return false }
            message = "Couldn't delete the playlist. \(ReefAPIError.message(for: error))"
            if ReefAPIError.isAmbiguous(error) {
                await reload(id, using: api)
            }
            return false
        }
        guard ticket.epoch == epoch else { return false }
        bumpDetail(id)
        details[id] = nil
        apply(.remove(id))
        return true
    }

    /// Appends tracks (placeholders are skipped). Returns whether the server added them.
    @discardableResult
    func add(_ tracks: [Track], to id: String, using api: ReefAPI) async -> Bool {
        let playable = tracks.filter { !$0.isPlaceholder }
        guard !playable.isEmpty else { return false }
        return await write(id, using: api, failure: "Couldn't add to the playlist.") {
            try await api.addTracks(playable, to: id)
        }
    }

    /// Removes the row at `index` of the loaded playlist; refused by the server when another track is there now.
    func remove(at index: Int, from id: String, using api: ReefAPI) async {
        guard stateServer == api.server, case .loaded(let detail) = details[id],
              detail.tracks.indices.contains(index), !busy.contains(id) else { return }
        let expected = detail.tracks[index].id
        var shown = detail.tracks
        shown.remove(at: index)
        details[id] = .loaded(PlaylistDetail(id: detail.id, name: detail.name, description: detail.description,
                                             tracks: shown))
        await write(id, using: api, failure: "Couldn't remove the song.") {
            try await api.removeTrack(at: index, expectedID: expected, from: id)
        }
    }

    /// Moves the row at `source` so it ends up at `destination` (both indexes into the loaded playlist). The row
    /// moves at once; the server's order replaces it, and a different order than expected is pointed out.
    func move(from source: Int, to destination: Int, in id: String, using api: ReefAPI) async {
        guard stateServer == api.server, case .loaded(let detail) = details[id], source != destination,
              detail.tracks.indices.contains(source), detail.tracks.indices.contains(destination),
              !busy.contains(id) else { return }
        var expected = detail.tracks
        expected.insert(expected.remove(at: source), at: destination)
        details[id] = .loaded(PlaylistDetail(id: detail.id, name: detail.name, description: detail.description,
                                             tracks: expected))
        await write(id, using: api, failure: "Couldn't move the song.", expectedOrder: expected.map(\.id)) {
            try await api.moveTrack(from: source, to: destination, in: id)
        }
    }

    // MARK: - Plumbing

    /// Runs one write for playlist `id` on `api.server` and publishes the playlist it answers with. With
    /// `expectedOrder`, an answer in another order is pointed out.
    @discardableResult
    private func write(_ id: String, using api: ReefAPI, failure: String, expectedOrder: [String]? = nil,
                       _ request: @escaping @MainActor () async throws -> PlaylistDetail) async -> Bool {
        guard let ticket = beginWrite(id, using: api) else { return false }
        defer { endWrite(ticket) }
        do {
            let detail = try await request()
            guard ticket.epoch == epoch else { return false }
            guard detail.id == id else {
                // Not this playlist's answer: publish nothing of it, show what the server has.
                message = "\(failure) \(Self.wrongPlaylist)"
                await reload(id, using: api)
                return false
            }
            publish(detail)
            if let expectedOrder, detail.tracks.map(\.id) != expectedOrder {
                message = "The playlist changed on another device. This is its order now."
            }
            return true
        } catch {
            guard ticket.epoch == epoch else { return false }
            if let status = (error as? ReefAPIError)?.status, status == 404 {
                message = "\(failure) It isn't on the server any more."
            } else if (error as? ReefAPIError)?.status == 409 {
                message = "\(failure) The playlist changed on another device; this is its latest version."
            } else {
                message = "\(failure) \(ReefAPIError.message(for: error))"
            }
            // Whatever happened, show what the server has now.
            await reload(id, using: api)
            return false
        }
    }

    private func beginWrite(_ id: String, using api: ReefAPI) -> WriteTicket? {
        adopt(api.server)
        guard !busy.contains(id) else { return nil }
        let token = nextToken()
        busy.insert(id)
        writeTokens[id] = token
        // A playlist read that started before this write must not publish over its answer.
        bumpDetail(id)
        return WriteTicket(id: id, token: token, epoch: epoch)
    }

    /// Ends the write, unless a server change already did (and maybe another write of the playlist began since).
    private func endWrite(_ ticket: WriteTicket) {
        guard ticket.epoch == epoch, writeTokens[ticket.id] == ticket.token else { return }
        writeTokens[ticket.id] = nil
        busy.remove(ticket.id)
    }

    private func reload(_ id: String, using api: ReefAPI) async {
        async let list: Void = loadList(using: api)
        async let detail: Void = loadDetail(id, using: api)
        _ = await (list, detail)
    }

    /// The server's answer for one playlist: its page and its row in the list.
    private func publish(_ detail: PlaylistDetail) {
        bumpDetail(detail.id)
        details[detail.id] = .loaded(detail)
        apply(.upsert(detail.summary))
    }

    /// A confirmed change to the list: shown now, and replayed onto list reads that may predate it.
    private func apply(_ write: ListWrite) {
        listWrites.record(write)
        if case .loaded(let rows) = summaries {
            summaries = .loaded(Self.replay([write], onto: rows))
        }
    }

    private static func replay(_ writes: [ListWrite], onto rows: [PlaylistSummary]) -> [PlaylistSummary] {
        writes.reduce(into: rows) { rows, write in
            switch write {
            case .upsert(let summary):
                if let index = rows.firstIndex(where: { $0.id == summary.id }) {
                    rows[index] = summary
                } else {
                    rows.insert(summary, at: 0)
                }
            case .remove(let id):
                rows.removeAll { $0.id == id }
            }
        }
    }

    private static let wrongPlaylist = "The server answered with another playlist."

    private func nextToken() -> Int {
        lastToken += 1
        return lastToken
    }

    @discardableResult
    private func bumpDetail(_ id: String) -> Int {
        let next = (detailGenerations[id] ?? 0) + 1
        detailGenerations[id] = next
        return next
    }

    private func adopt(_ server: ServerAddress) {
        guard stateServer != server else { return }
        stateServer = server
        reset()
    }

    /// A new epoch: nothing on its way publishes or ends anything any more.
    private func reset() {
        epoch += 1
        summaries = .idle
        details = [:]
        busy = []
        isCreating = false
        message = nil
        listWrites.reset()
        writeTokens = [:]
        createToken = nil
    }
}
