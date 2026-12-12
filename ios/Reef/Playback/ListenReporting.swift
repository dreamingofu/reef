import Foundation

/// One play of one queue selection, as the listen log counts it: the seconds actually heard, added up from the
/// current load's progress while audio really plays, bounded by how much monotonic time passed (a seek forward
/// jumps further than that and counts nothing; going back counts nothing). Seeks, stalls, pauses, interruptions,
/// loading and retries clear the baseline, so the gap they leave never counts (the web player's `L.playedDelta`).
@MainActor
final class ListenRecord {
    let track: Track
    /// The server the play happened on: its reports go there, even after a server change.
    let api: ReefAPI
    let startedAt: Date
    private(set) var played: Double = 0
    /// Streamed from the Navidrome copy of a non-library track.
    var viaLibrary = false

    private var lastPosition: Double?
    private var lastUptime: Double?
    /// What the server confirmed last, what is on its way, and the newer report waiting for it (one request per
    /// play at a time, so a later report never races an earlier one).
    fileprivate var sent: Mark?
    fileprivate var sending: Mark?
    fileprivate var pending: ListenReport?
    /// Personalisation: whether the play ping went, and the listened seconds at the last heartbeat.
    fileprivate var personalStarted = false
    fileprivate var personalBeat: Double = 0

    fileprivate struct Mark: Equatable {
        let played: Double
        let skipped: Bool

        init(_ report: ListenReport) {
            played = report.played
            skipped = report.skipped
        }

        func covers(_ played: Double, skipped: Bool) -> Bool {
            self.played >= played - 0.5 && self.skipped == skipped
        }
    }

    /// Slack for callback jitter: progress may run this far ahead of the monotonic clock.
    static let tolerance: Double = 1.5

    init(track: Track, api: ReefAPI, startedAt: Date) {
        self.track = track
        self.api = api
        self.startedAt = startedAt
    }

    /// Audio rendered up to `position` at monotonic `uptime`: adds what was heard since the last call.
    func advance(to position: Double, at uptime: Double) {
        defer {
            lastPosition = position
            lastUptime = uptime
        }
        guard let lastPosition, let lastUptime, position.isFinite, uptime.isFinite else { return }
        let delta = position - lastPosition
        guard delta > 0 else { return }
        let allowed = max(0, uptime - lastUptime) + Self.tolerance
        if delta <= allowed {
            played += delta
        }
    }

    /// Not listening now (paused, seeking, stalled, loading, retrying): the next progress starts a new baseline.
    func resetBaseline() {
        lastPosition = nil
        lastUptime = nil
    }

    /// The report to send now, or nil: under a second, or already sent (or on its way) with the same time and flag.
    func report(skipped: Bool, endedAt: Date) -> ListenReport? {
        let played = (self.played * 10).rounded() / 10
        guard played >= 1 else { return nil }
        if sent?.covers(played, skipped: skipped) == true || sending?.covers(played, skipped: skipped) == true {
            return nil
        }
        let started = Int(startedAt.timeIntervalSince1970.rounded(.down))
        return ListenReport(track: track, played: played, startedAt: started,
                            endedAt: max(started, Int(endedAt.timeIntervalSince1970.rounded(.down))),
                            skipped: skipped, viaLibrary: viaLibrary)
    }
}

/// Sends listen reports and opt-in personalisation pings. Tests substitute a recorder.
@MainActor
protocol ListenSending: AnyObject {
    /// Whether the server stored the report.
    func sendListen(_ report: ListenReport, using api: ReefAPI) async -> Bool
    func sendPersonalPlay(_ trackID: String, using api: ReefAPI) async
    func sendPersonalProgress(_ trackID: String, at seconds: Int, using api: ReefAPI) async
}

@MainActor
final class APIListenSender: ListenSending {
    func sendListen(_ report: ListenReport, using api: ReefAPI) async -> Bool {
        do {
            try await api.reportListen(report)
            return true
        } catch {
            Log.playback.error("Listen report failed: \(ReefAPIError.message(for: error), privacy: .public)")
            return false
        }
    }

    func sendPersonalPlay(_ trackID: String, using api: ReefAPI) async {
        try? await api.reportPersonalPlay(trackID)
    }

    func sendPersonalProgress(_ trackID: String, at seconds: Int, using api: ReefAPI) async {
        try? await api.reportPersonalProgress(trackID, at: seconds)
    }
}

/// Reports plays from `ListenRecord`s. One request per play at a time: a newer report of a play waits for the one
/// on its way and replaces any older waiting one, so the final report (a skip, the full time) always lands last.
/// At most `maxInFlight` requests run at once; plays beyond that wait their turn, holding their report and the
/// server they played on. A report is never re-sent on failure (the write may have happened); a newer one still
/// goes, and the server folds it into the same entry (id + `started_at`). A background checkpoint holds background
/// time from the system until the reports are answered, so suspension does not cut them off.
@MainActor
final class ListenReporter {
    private let sender: any ListenSending
    private let background: (any BackgroundTaskRunning)?
    private(set) var inFlight = 0
    /// Plays with a report waiting for a free request, oldest first.
    private var waiting: [ListenRecord] = []
    private var personalInFlight = 0
    static let maxInFlight = 6
    /// Plays waiting beyond this many drop the oldest waiting report (the server is not answering anyway).
    static let maxWaiting = 64
    /// Seconds of listening between personalisation heartbeats (the web player's 10 s).
    static let personalInterval: Double = 10

    /// The background time held since the last checkpoint, and which request for time it answered.
    private var hold: (generation: Int, token: BackgroundTaskToken)?
    private var holdGeneration = 0
    /// A request for time that expired before it was even granted (ended as soon as it is).
    private var expiredEarly: Int?

    init(sender: any ListenSending, background: (any BackgroundTaskRunning)? = nil) {
        self.sender = sender
        self.background = background
    }

    var waitingCount: Int { waiting.count }
    /// Whether background time is held for reports on their way.
    var holdsBackgroundTime: Bool { hold != nil }
    private var isIdle: Bool { inFlight == 0 && waiting.isEmpty }

    /// The app is leaving the foreground: report `record`'s play so far (nil: no play now). Background time is
    /// asked for before the report is started and held until every report on its way or waiting has been answered
    /// (stored or failed), including one that was already on its way when nothing new needed saying, or until the
    /// system's time runs out or the app is back in the foreground. Overlapping checkpoints share one hold. Nothing
    /// is re-sent when the time runs out: a report cut off by suspension finishes or fails when the app runs again.
    func checkpoint(_ record: ListenRecord?, at now: Date) {
        beginHold()
        if let record {
            report(record, skipped: false, at: now)
        }
        endHoldIfIdle()
    }

    /// Back in the foreground: the app runs anyway, the background time goes back.
    func appDidBecomeActive() {
        endHold()
    }

    /// Sends `record`'s play so far, unless there is nothing new to say.
    func report(_ record: ListenRecord, skipped: Bool, at now: Date) {
        guard let body = record.report(skipped: skipped, endedAt: now) else { return }
        record.pending = body
        start(record)
    }

    private func start(_ record: ListenRecord) {
        guard record.sending == nil, let body = record.pending else { return }
        guard inFlight < Self.maxInFlight else {
            if !waiting.contains(where: { $0 === record }) {
                waiting.append(record)
                if waiting.count > Self.maxWaiting {
                    let dropped = waiting.removeFirst()
                    dropped.pending = nil
                    Log.playback.error("Listen report dropped: the server isn't answering")
                }
            }
            return
        }
        record.pending = nil
        let mark = ListenRecord.Mark(body)
        record.sending = mark
        inFlight += 1
        Task { [sender] in
            let stored = await sender.sendListen(body, using: record.api)
            self.inFlight -= 1
            record.sending = nil
            if stored {
                record.sent = mark
            }
            // A newer report of this play waited for this one; then other plays waiting for a request.
            if let newer = record.pending,
               record.sent?.covers(newer.played, skipped: newer.skipped) == true {
                record.pending = nil
            }
            self.start(record)
            self.drain()
            self.endHoldIfIdle()
        }
    }

    private func drain() {
        while inFlight < Self.maxInFlight, !waiting.isEmpty {
            start(waiting.removeFirst())
        }
    }

    private func beginHold() {
        guard hold == nil, let background else { return }
        holdGeneration += 1
        let generation = holdGeneration
        guard let token = background.begin("Reef listen report", expired: { [weak self] in
            self?.holdExpired(generation)
        }) else { return }
        if expiredEarly == generation {
            expiredEarly = nil
            background.end(token)
            return
        }
        hold = (generation, token)
    }

    private func holdExpired(_ generation: Int) {
        if hold?.generation == generation {
            Log.playback.error("Background time ran out before the listen reports were answered")
            endHold()
        } else if hold == nil, generation == holdGeneration {
            expiredEarly = generation
        }
    }

    private func endHoldIfIdle() {
        if isIdle {
            endHold()
        }
    }

    /// Gives the held time back, once: the hold is cleared before the token is ended.
    private func endHold() {
        guard let held = hold, let background else { return }
        hold = nil
        background.end(held.token)
    }

    /// Personalisation pings for a play that is being heard: the play once, then a heartbeat every 10 s of
    /// listening with the track position. Only called when the server's settings allow it; best effort (a ping
    /// that finds four others on their way is dropped, the server throttles them anyway).
    func personalize(_ record: ListenRecord, position: Double) {
        guard TrackID.sourceKey(record.track.id) == "yt", !record.track.isPlaceholder, record.played > 0 else { return }
        let id = record.track.id
        let api = record.api
        if !record.personalStarted {
            record.personalStarted = true
            record.personalBeat = record.played
            send { sender in await sender.sendPersonalPlay(id, using: api) }
        } else if record.played - record.personalBeat >= Self.personalInterval {
            record.personalBeat = record.played
            guard let seconds = Int(exactly: max(0, position).rounded(.down)) else { return }
            send { sender in await sender.sendPersonalProgress(id, at: seconds, using: api) }
        }
    }

    private func send(_ work: @escaping @MainActor (any ListenSending) async -> Void) {
        guard personalInFlight < 4 else { return }
        personalInFlight += 1
        Task { [sender] in
            await work(sender)
            self.personalInFlight -= 1
        }
    }
}
