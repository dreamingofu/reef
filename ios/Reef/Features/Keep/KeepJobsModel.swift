import Foundation
import Observation

/// Keeps ("Download to Android"): saving tracks on the Android server (`POST /api/download`, or a page's songs with
/// `POST /api/download/batch` in bounded batches), never on the phone, and their progress (`GET /api/jobs`). One per app with at most one poll, which runs only while a keep is active, at a fixed
/// cadence (slower after failures, and it gives up after a few), and stops when the server changes.
///
/// Reads (a refresh or a poll) publish in the order they were sent: an answer older than the one shown is
/// dropped. A keep the server confirmed while a read was on its way is added to that read's snapshot when it isn't
/// there yet. A server change starts a new epoch; nothing from an earlier one publishes, even on the same server.
@MainActor
@Observable
final class KeepJobsModel {
    /// The server's keeps, newest first.
    private(set) var jobs: [KeepJob] = []
    /// What the last failed keep should tell the listener; the view clears it.
    var message: String?
    /// Tracks with a keep request on its way.
    private(set) var pending: Set<String> = []

    /// Keeps this app started, shown even after they finish (until the server forgets them).
    private var started: Set<String> = []
    private var stateServer: ServerAddress?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private let sleeper: any Sleeper
    /// The server epoch: bumped by every server change.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var confirmedKeeps = ConfirmedWrites<KeepJob>()
    /// The newest read whose answer is shown.
    @ObservationIgnored private var shownRead = 0
    /// The keep each pending track is waiting for; only that one ends it.
    @ObservationIgnored private var pendingTokens: [String: Int] = [:]
    @ObservationIgnored private var lastToken = 0
    /// Called when a keep finishes (the kept list changed on the server).
    @ObservationIgnored var onKeepFinished: (@MainActor (ReefAPI) -> Void)?
    /// Each page's latest batch on `stateServer`, by the page's key.
    private var batches: [String: KeepBatchSummary] = [:]

    static let interval: Duration = .seconds(2)
    static let maxInterval: Duration = .seconds(30)
    static let maxFailures = 5

    init(sleeper: any Sleeper) {
        self.sleeper = sleeper
    }

    var isPolling: Bool { pollTask != nil }

    /// The keeps worth showing on `server`: running ones and the ones this app started.
    func visibleJobs(on server: ServerAddress) -> [KeepJob] {
        guard stateServer == server else { return [] }
        return jobs.filter { $0.status.isActive || started.contains($0.id) }
    }

    /// The newest keep of `trackID` on `server`.
    func job(for trackID: String, on server: ServerAddress) -> KeepJob? {
        guard stateServer == server else { return nil }
        return jobs.first { $0.trackID == trackID }
    }

    func serverDidChange() {
        generation += 1
        pollTask?.cancel()
        pollTask = nil
        stateServer = nil
        jobs = []
        started = []
        pending = []
        message = nil
        confirmedKeeps.reset()
        pendingTokens = [:]
        batches = [:]
    }

    /// The page `key`'s latest batch on `server`.
    func batch(_ key: String, on server: ServerAddress) -> KeepBatchSummary? {
        stateServer == server ? batches[key] : nil
    }

    /// Whether a keep of `track` is running on `server` or on its way there.
    func isBusy(_ track: Track, on server: ServerAddress) -> Bool {
        pending.contains(track.id) || job(for: track.id, on: server)?.status.isActive == true
    }

    /// A kept copy was deleted on `server`: its finished keeps go from what's shown (the server forgot them too), so
    /// nothing says it is saved any more and it can be downloaded again.
    func keptCopyDeleted(_ trackIDs: Set<String>, on server: ServerAddress) {
        guard stateServer == server else { return }
        let gone = Set(jobs.filter { trackIDs.contains($0.trackID) && !$0.status.isActive }.map(\.id))
        jobs.removeAll { gone.contains($0.id) }
        started.subtract(gone)
    }

    /// Asks the server to keep `track`. A keep that is already running is followed instead of started again.
    func keep(_ track: Track, using api: ReefAPI) async {
        guard !track.isPlaceholder, !pending.contains(track.id) else { return }
        adopt(api.server)
        let epoch = generation
        let token = beginPending([track.id])
        defer { endPending([track.id], token: token, epoch: epoch) }
        do {
            switch try await api.keep(track) {
            case .queued(let job), .alreadyKeeping(let job):
                guard epoch == generation else { return }
                started.insert(job.id)
                confirmedKeeps.record(job)
                upsert(job)
                startPolling(using: api)
            case .alreadyKept:
                guard epoch == generation else { return }
                message = "“\(track.title)” is already in your library."
                onKeepFinished?(api)
            }
        } catch {
            guard epoch == generation else { return }
            message = "Couldn't keep “\(track.title)”. \(ReefAPIError.message(for: error))"
            // A keep that may have started anyway shows up in the server's list.
            if ReefAPIError.isAmbiguous(error) {
                await refresh(using: api)
            }
        }
    }

    /// Reads the server's keeps once, and follows them while any is running.
    func refresh(using api: ReefAPI) async {
        adopt(api.server)
        let current = generation
        let read = confirmedKeeps.startRead()
        let fresh = try? await api.jobs()
        guard current == generation else { return }
        let confirmed = confirmedKeeps.finishRead(read)
        guard let fresh, publish(fresh, read: read, confirmed: confirmed, using: api) else { return }
        if jobs.contains(where: \.status.isActive) {
            startPolling(using: api)
        }
    }

    // MARK: - A page's songs at once

    /// Which of `tracks` a batch sends (each song once, in page order) and how many it leaves out and why.
    static func plan(_ tracks: [Track], isKept: (Track) -> Bool, canKeep: (Track) -> Bool,
                     isBusy: (Track) -> Bool) -> (send: [Track], summary: KeepBatchSummary) {
        var seen = Set<String>()
        var send: [Track] = []
        var summary = KeepBatchSummary()
        for track in tracks where seen.insert(track.id).inserted {
            summary.total += 1
            if track.isPlaceholder {
                summary.unmatched += 1
            } else if isKept(track) {
                summary.alreadyKept += 1
            } else if isBusy(track) {
                summary.inProgress += 1
            } else if !canKeep(track) {
                summary.unsupported += 1
            } else {
                send.append(track)
            }
        }
        summary.toSend = send.count
        return (send, summary)
    }

    /// Downloads a page's songs to the Android server: the ones `plan` sends, in batches of at most
    /// `ReefAPI.keepBatchLimit`, one after another, each POSTed once. Keeps it starts are followed by the one poll.
    /// A batch whose answer is lost or unreadable is never sent again: the server's keeps are read instead, and the
    /// rest isn't sent. A server change ends it; nothing of the old server's answers publishes.
    func keepAll(_ tracks: [Track], key: String, using api: ReefAPI, isKept: (Track) -> Bool,
                 canKeep: (Track) -> Bool) async {
        adopt(api.server)
        guard batches[key]?.isFinished != false else { return }
        let server = api.server
        let (send, initial) = Self.plan(tracks, isKept: isKept, canKeep: canKeep,
                                        isBusy: { isBusy($0, on: server) })
        let epoch = generation
        var summary = initial
        batches[key] = summary
        var followRunning = false
        var offset = 0
        while offset < send.count {
            let chunk = Array(send[offset..<min(offset + ReefAPI.keepBatchLimit, send.count)])
            guard epoch == generation else { return }
            if Task.isCancelled {
                summary.notSent += send.count - offset
                break
            }
            let ids = chunk.map(\.id)
            let token = beginPending(ids)
            do {
                let answer = try await api.keepBatch(chunk)
                endPending(ids, token: token, epoch: epoch)
                guard epoch == generation else { return }
                summary.sent += chunk.count
                summary.queued += answer.queued.count
                for job in answer.queued {
                    started.insert(job.id)
                    confirmedKeeps.record(job)
                    upsert(job)
                }
                for skip in answer.skipped {
                    switch skip.reason {
                    case "kept": summary.alreadyKept += 1
                    case "keeping":
                        summary.inProgress += 1
                        followRunning = true
                    default: summary.unsupported += 1
                    }
                }
                let answered = answer.queued.count + answer.skipped.count
                summary.failed += max(chunk.count - answered, 0)
                batches[key] = summary
                if !answer.queued.isEmpty {
                    startPolling(using: api)
                }
            } catch {
                endPending(ids, token: token, epoch: epoch)
                guard epoch == generation else { return }
                summary.failed += chunk.count
                summary.notSent += send.count - offset - chunk.count
                message = "Couldn't download every song to Android. \(ReefAPIError.message(for: error))"
                // Some of these may have started anyway: the server's keeps say which.
                followRunning = followRunning || ReefAPIError.isAmbiguous(error)
                break
            }
            offset += chunk.count
        }
        summary.isFinished = true
        batches[key] = summary
        if followRunning {
            await refresh(using: api)
        }
    }

    private func beginPending(_ ids: [String]) -> Int {
        lastToken += 1
        for id in ids {
            pendingTokens[id] = lastToken
            pending.insert(id)
        }
        return lastToken
    }

    /// Not after a server change: another keep of these tracks may be pending since.
    private func endPending(_ ids: [String], token: Int, epoch: Int) {
        guard epoch == generation else { return }
        for id in ids where pendingTokens[id] == token {
            pendingTokens[id] = nil
            pending.remove(id)
        }
    }

    private func startPolling(using api: ReefAPI) {
        guard pollTask == nil else { return }
        let current = generation
        pollTask = Task { [weak self] in
            await self?.poll(using: api, generation: current)
        }
    }

    private func poll(using api: ReefAPI, generation current: Int) async {
        var delay = Self.interval
        var failures = 0
        defer {
            if current == generation {
                pollTask = nil
            }
        }
        while current == generation, jobs.contains(where: \.status.isActive) {
            do {
                try await sleeper.sleep(for: delay)
            } catch {
                return
            }
            guard current == generation, !Task.isCancelled else { return }
            let read = confirmedKeeps.startRead()
            do {
                let fresh = try await api.jobs()
                guard current == generation else { return }
                let confirmed = confirmedKeeps.finishRead(read)
                guard !Task.isCancelled else { return }
                publish(fresh, read: read, confirmed: confirmed, using: api)
                delay = Self.interval
                failures = 0
            } catch {
                guard current == generation else { return }
                _ = confirmedKeeps.finishRead(read)
                guard !Task.isCancelled else { return }
                failures += 1
                if failures >= Self.maxFailures {
                    message = "Lost track of your keeps: \(ReefAPIError.message(for: error)) Open Library to check again."
                    return
                }
                delay = min(delay * 2, Self.maxInterval)
            }
        }
    }

    /// Shows the server's keeps from read `read`, unless a newer read's answer is already shown; keeps confirmed
    /// while it was on its way and missing from it are added. Returns whether it was shown.
    @discardableResult
    private func publish(_ fresh: [KeepJob], read: Int, confirmed: [KeepJob], using api: ReefAPI) -> Bool {
        guard read > shownRead else { return false }
        shownRead = read
        var snapshot = fresh
        for job in confirmed where !snapshot.contains(where: { $0.id == job.id }) {
            snapshot.insert(job, at: 0)
        }
        let wasActive = Set(jobs.filter(\.status.isActive).map(\.id))
        jobs = snapshot
        if snapshot.contains(where: { wasActive.contains($0.id) && $0.status == .done }) {
            onKeepFinished?(api)
        }
        return true
    }

    private func upsert(_ job: KeepJob) {
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[index] = job
        } else {
            jobs.insert(job, at: 0)
        }
    }

    private func adopt(_ server: ServerAddress) {
        guard stateServer != server else { return }
        serverDidChange()
        stateServer = server
    }
}

/// What a page's "Download to Android" did (or is doing): how many songs it sent and why it left the others out.
struct KeepBatchSummary: Equatable, Sendable {
    /// Distinct songs on the page.
    var total = 0
    /// Songs the batch sends.
    var toSend = 0
    /// Songs whose batch the server answered.
    var sent = 0
    var queued = 0
    var alreadyKept = 0
    var inProgress = 0
    /// Songs whose source can't be downloaded (a catalog source's, say).
    var unsupported = 0
    /// Import placeholders not matched to a song yet.
    var unmatched = 0
    /// Sent, but not confirmed: the answer was lost or unreadable.
    var failed = 0
    /// Left unsent after a failure.
    var notSent = 0
    var isFinished = false

    /// One line for the page.
    var text: String {
        guard isFinished else {
            return "Sending \(Self.songs(sent)) of \(toSend) to Android…"
        }
        var parts: [String] = []
        if queued > 0 { parts.append("Downloading \(Self.songs(queued)) to Android") }
        if alreadyKept > 0 { parts.append("\(alreadyKept) already on Android") }
        if inProgress > 0 { parts.append("\(inProgress) already downloading") }
        if unsupported > 0 { parts.append("\(unsupported) can't be downloaded") }
        if unmatched > 0 { parts.append("\(unmatched) not matched yet") }
        if failed > 0 { parts.append("\(failed) not confirmed") }
        if notSent > 0 { parts.append("\(notSent) not sent") }
        if queued == 0 && failed == 0 && notSent == 0 {
            parts.insert("Nothing new to download", at: 0)
        }
        return parts.joined(separator: " · ")
    }

    static func songs(_ count: Int) -> String {
        count == 1 ? "1 song" : "\(count) songs"
    }
}
