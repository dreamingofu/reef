import Foundation
import Observation

/// The app's single player: queue, current track, transport state and the listener's intent.
///
/// One instance is created by the app at launch and handed to views through the environment; no tab, sheet or
/// view owns it, so switching tabs or dismissing Now Playing never stops audio.
///
/// Intent (`wantsToPlay`) is what the listener last asked for. Only Play / Pause and the system's "the old output
/// device went away" change it. An interruption pauses the engine without changing intent; it lasts until the
/// system ends it or gives the audio session back to a Play, and playback resumes only when the listener still
/// wants to play. Media callbacks never restart audio that the listener paused.
///
/// The queue is a `PlaybackQueue` of occurrences (the same song may be queued twice). An import placeholder is
/// matched with `/api/match` when it is about to play, never streamed itself. A kept track streams its library copy
/// when the server allows it (`StreamPolicy`), falling back to its own id once per selection if that copy fails.
/// The queue, position and modes are saved per server (`PlaybackSessionStoring`) and come back paused. Plays are
/// reported to the listen log as the seconds actually heard (`ListenRecord`).
@MainActor
@Observable
final class PlaybackController {
    private(set) var queueState = PlaybackQueue()
    private(set) var status: PlaybackStatus = .idle
    private(set) var wantsToPlay = false
    /// Seconds into the current track.
    private(set) var elapsed: Double = 0
    /// Finite seconds, or nil while unknown.
    private(set) var duration: Double?
    /// Retries used on the current track.
    private(set) var retryCount = 0
    /// The current load streams the library (Navidrome) copy of a track from another source.
    private(set) var isStreamingLibraryCopy = false
    /// Grows with every listener command (a selection, Play, Pause, Next, Previous, Seek, Stop, a queue edit, a
    /// mode change, a server change) and with the pause for a lost output device (that pause must hold), never
    /// with interruptions or media events. Work that awaited something (a mix's radio) compares it to know whether
    /// to still start playback.
    @ObservationIgnored private(set) var commandRevision: UInt64 = 0

    var queue: [Track] { queueState.entries.map(\.track) }
    var entries: [QueueEntry] { queueState.entries }
    var currentIndex: Int? { queueState.currentIndex }
    var currentEntry: QueueEntry? { queueState.current }
    var currentTrack: Track? { queueState.current?.track }
    var repeatMode: RepeatMode { queueState.repeatMode }
    var isShuffled: Bool { queueState.isShuffled }

    var hasNext: Bool { queueState.nextIndex != nil }

    var hasPrevious: Bool { currentTrack != nil }

    /// Seeking means something: the track is loaded and its length known.
    var canSeek: Bool { currentTrack != nil && duration != nil }

    @ObservationIgnored private var api: ReefAPI
    @ObservationIgnored private let engine: any MediaEngine
    @ObservationIgnored private let audioSession: any AudioSessionControlling
    @ObservationIgnored private let nowPlaying: any NowPlayingPublishing
    @ObservationIgnored private let sleeper: any Sleeper
    @ObservationIgnored private let retryPolicy: RetryPolicy
    @ObservationIgnored private let clock: any PlaybackClock
    @ObservationIgnored private let sessionStore: (any PlaybackSessionStoring)?
    @ObservationIgnored private let listens: ListenReporter?
    @ObservationIgnored private var random: PlaybackRandom

    @ObservationIgnored private var loadCounter: UInt64 = 0
    /// The load whose events count; anything else is a stale callback.
    @ObservationIgnored private var activeLoad: MediaLoadID?
    @ObservationIgnored private var isReady = false
    /// A position to apply once the item is ready (a seek before ready, or a retry resuming).
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var isInterrupted = false
    /// The listener pressed Play while the session was still interrupted: resume when the interruption ends.
    @ObservationIgnored private var playRequestedDuringInterruption = false
    /// The load whose failure was already handled; its further callbacks (AVPlayer can report one failure twice)
    /// are ignored.
    @ObservationIgnored private var failedLoad: MediaLoadID?
    /// The current row isn't loaded (a failure, a cancelled retry or match, a restored session, an edit while
    /// paused), so Play has to load it.
    @ObservationIgnored private var needsReload = false
    /// That load follows a stream failure: ask the server for a fresh upstream URL.
    @ObservationIgnored private var reloadNeedsFreshURL = false
    /// Grows with every new selection (another row, or the same row chosen again): a placeholder match or the
    /// library-copy fallback belongs to one selection.
    @ObservationIgnored private var selection: UInt64 = 0
    /// The library copy failed during this selection: stream the track's own id.
    @ObservationIgnored private var libraryCopyFailed = false
    /// The next saved-copy step of a kept song in this selection (file, then library copy, then neither).
    @ObservationIgnored private var savedCopyStep = SavedCopyStep.file
    /// The step the current load asked for; nil when it carried no saved query.
    @ObservationIgnored private var loadedSavedCopyStep: SavedCopyStep?
    @ObservationIgnored private var matchTask: Task<Void, Never>?
    /// What the server allows (library copies, personalisation), for `api.server` only; nil while unknown.
    @ObservationIgnored private(set) var policy: StreamPolicy?
    /// The current selection's play, for the listen log.
    @ObservationIgnored private var listen: ListenRecord?
    /// Seeks sent to the engine and not completed yet: progress until they complete may be from before the jump
    /// (already on its way), so it never counts as listening. Only accounting waits; playback doesn't.
    @ObservationIgnored private var seeksInFlight = 0
    @ObservationIgnored private var lastProgressSave: Double = -.infinity

    /// Seconds after which Previous restarts the track instead of going back.
    static let restartThreshold: Double = 3
    /// While playing, the session's position is saved at most this often.
    static let sessionSaveInterval: Double = 15

    init(
        api: ReefAPI,
        engine: any MediaEngine,
        audioSession: any AudioSessionControlling,
        nowPlaying: any NowPlayingPublishing,
        sleeper: any Sleeper,
        retryPolicy: RetryPolicy = .standard,
        clock: (any PlaybackClock)? = nil,
        sessionStore: (any PlaybackSessionStoring)? = nil,
        listens: ListenReporter? = nil,
        randomSeed: UInt64? = nil
    ) {
        self.api = api
        self.engine = engine
        self.audioSession = audioSession
        self.nowPlaying = nowPlaying
        self.sleeper = sleeper
        self.retryPolicy = retryPolicy
        self.clock = clock ?? SystemPlaybackClock()
        self.sessionStore = sessionStore
        self.listens = listens
        random = PlaybackRandom(seed: randomSeed)
        engine.onEvent = { [weak self] id, event in
            self?.handle(event, from: id)
        }
    }

    // MARK: - Listener commands

    /// Replaces the queue with `tracks` and starts `tracks[index]`. Import placeholders are queued too and matched
    /// when they are about to play.
    func play(_ tracks: [Track], startingAt index: Int) {
        commandRevision += 1
        guard tracks.indices.contains(index) else { return }
        closeListen(skipped: true)
        queueState.replace(with: tracks, startingAt: index, using: &random)
        wantsToPlay = true
        reclaimSessionIfInterrupted()
        if isInterrupted {
            playRequestedDuringInterruption = true
        }
        guard let start = queueState.currentIndex else { return }
        load(index: start)
        saveSession()
    }

    /// Resumes the current track. After a failure it reloads the track from where it stopped, with a fresh
    /// retry budget.
    func play() {
        commandRevision += 1
        resume()
    }

    func pause() {
        commandRevision += 1
        halt()
        saveSession()
    }

    /// Play, as the listener's intent (or the system's, when an interruption ends).
    private func resume() {
        guard let currentIndex else { return }
        wantsToPlay = true
        reclaimSessionIfInterrupted()
        if isInterrupted {
            // The system still holds the session (e.g. a call): remember the request, keep the engine paused.
            playRequestedDuringInterruption = true
            publishNowPlaying()
            return
        }
        if needsReload {
            load(index: currentIndex, resumeAt: elapsed, fresh: reloadNeedsFreshURL ? Self.freshToken() : nil,
                 newSelection: false)
            return
        }
        guard isReady else {
            // Still loading or waiting for a retry: the ready handler starts audio.
            publishNowPlaying()
            return
        }
        startEngine()
    }

    /// Pause, as the listener's intent (or the system's, when the output device went away).
    private func halt() {
        wantsToPlay = false
        playRequestedDuringInterruption = false
        cancelRetry()
        if matchTask != nil {
            // A match nobody waits for: Play looks it up again.
            cancelMatch()
            needsReload = true
        }
        engine.pause()
        listen?.resetBaseline()
        checkpointListen()
        switch status {
        case .idle, .failed:
            break
        default:
            // A cancelled retry leaves `needsReload` set, so Play reloads the track where it failed.
            status = .paused
        }
        publishNowPlaying()
    }

    func togglePlayPause() {
        if wantsToPlay {
            pause()
        } else {
            play()
        }
    }

    /// The following row (the first after the last when repeating all). Repeat-one doesn't hold a manual skip.
    func next() {
        commandRevision += 1
        guard let next = queueState.nextIndex else { return }
        closeListen(skipped: true)
        load(index: next)
        saveSession()
    }

    /// Restarts the track when it has played a few seconds (or is the first), otherwise goes back one.
    func previous() {
        commandRevision += 1
        guard let currentIndex else { return }
        if elapsed > Self.restartThreshold || currentIndex == 0 {
            seek(to: 0)
        } else {
            closeListen(skipped: true)
            load(index: currentIndex - 1)
            saveSession()
        }
    }

    func seek(to seconds: Double) {
        commandRevision += 1
        guard currentTrack != nil, seconds.isFinite else { return }
        let target = min(max(seconds, 0), duration ?? .greatestFiniteMagnitude)
        elapsed = target
        // Seeking is not listening: the jump never counts.
        listen?.resetBaseline()
        if isReady {
            seekEngine(to: target)
        } else {
            pendingSeek = target
        }
        publishNowPlaying()
        saveSession()
    }

    func perform(_ command: RemoteCommand) {
        switch command {
        case .play: play()
        case .pause: pause()
        case .togglePlayPause: togglePlayPause()
        case .next: next()
        case .previous: previous()
        case .seek(let seconds): seek(to: seconds)
        }
    }

    /// Stops and forgets the queue (and its saved session).
    func stop() {
        commandRevision += 1
        closeListen(skipped: true)
        reset()
        saveSession()
    }

    /// Stream URLs belong to one server: the old server's session is saved and playback stops (with any pending
    /// retry or match); the new server's own session comes back, paused.
    func serverDidChange(to api: ReefAPI) {
        commandRevision += 1
        saveSession()
        closeListen(skipped: true)
        reset()
        // The old server's settings say nothing about this one.
        policy = nil
        self.api = api
        restoreSession()
    }

    // MARK: - Queue editing and modes

    /// Plays the row `id` (a tap in the queue).
    func select(_ id: UUID) {
        commandRevision += 1
        guard let index = queueState.index(of: id) else { return }
        closeListen(skipped: true)
        wantsToPlay = true
        reclaimSessionIfInterrupted()
        if isInterrupted {
            playRequestedDuringInterruption = true
        }
        load(index: index)
        saveSession()
    }

    /// Removes the row `id`. Removing the current row moves on to the row that followed it, playing only if
    /// playback was on; removing the last row (or the current row while paused) leaves the new current row
    /// paused and unloaded, so nothing starts by itself.
    func remove(_ id: UUID) {
        commandRevision += 1
        let isCurrent = currentEntry?.id == id
        if isCurrent {
            closeListen(skipped: true)
        }
        switch queueState.remove(id) {
        case .notFound:
            return
        case .other:
            break
        case .current(nil, _):
            reset()
        case .current(let replacement?, let wasLast):
            if wantsToPlay, !wasLast {
                load(index: replacement)
            } else {
                prepare(index: replacement)
            }
        }
        saveSession()
        publishNowPlaying()
    }

    /// Moves upcoming rows (offsets count from the first row after the current one).
    func moveUpcoming(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        commandRevision += 1
        queueState.moveUpcoming(fromOffsets: offsets, toOffset: destination)
        saveSession()
        publishNowPlaying()
    }

    /// Queues `tracks` right after the current row. Into an empty queue they become current, paused.
    func playNext(_ tracks: [Track]) {
        commandRevision += 1
        let wasEmpty = queueState.entries.isEmpty
        guard !queueState.insertNext(tracks).isEmpty else { return }
        if wasEmpty, let index = queueState.currentIndex {
            prepare(index: index)
        }
        saveSession()
        publishNowPlaying()
    }

    /// Queues `tracks` at the end. Into an empty queue they become current, paused.
    func addToQueue(_ tracks: [Track]) {
        commandRevision += 1
        let wasEmpty = queueState.entries.isEmpty
        guard !queueState.append(tracks).isEmpty else { return }
        if wasEmpty, let index = queueState.currentIndex {
            prepare(index: index)
        }
        saveSession()
        publishNowPlaying()
    }

    func setShuffle(_ on: Bool) {
        commandRevision += 1
        queueState.setShuffle(on, using: &random)
        saveSession()
        publishNowPlaying()
    }

    func setRepeatMode(_ mode: RepeatMode) {
        commandRevision += 1
        queueState.repeatMode = mode
        saveSession()
        publishNowPlaying()
    }

    func cycleRepeatMode() {
        setRepeatMode(repeatMode.following)
    }

    // MARK: - Server policy, session, app lifecycle

    /// What `server` allows, once its sources and settings answered (nil: unknown, the track's own id streams).
    /// An answer for a server that is no longer current is ignored.
    func updatePolicy(_ policy: StreamPolicy?, for server: ServerAddress) {
        guard server == api.server else { return }
        self.policy = policy
    }

    /// Brings back this server's saved queue, paused: nothing loads, streams or activates audio (and no placeholder
    /// is matched) until the listener presses Play, which resumes at the saved position once the item is ready.
    func restoreSession() {
        guard queueState.entries.isEmpty, let saved = sessionStore?.load(for: api.server),
              let (queue, position) = saved.restored(), let index = queue.currentIndex else { return }
        queueState = queue
        prepare(index: index, at: position)
    }

    /// The app went to the background: save where it is and report the play so far (an update of the same entry
    /// if it goes on), under background time held until the reports on their way are answered.
    func appDidEnterBackground() {
        saveSession()
        checkpointListen()
    }

    /// The app is in the foreground again: the listen reports no longer need background time.
    func appDidBecomeActive() {
        listens?.appDidBecomeActive()
    }

    // MARK: - System events

    func interruptionBegan() {
        guard currentTrack != nil else { return }
        isInterrupted = true
        playRequestedDuringInterruption = false
        cancelRetry()
        engine.pause()
        listen?.resetBaseline()
        checkpointListen()
        switch status {
        case .idle, .failed:
            break
        default:
            status = .paused
        }
        publishNowPlaying()
        saveSession()
    }

    /// `shouldResume` is the system's `AVAudioSession.InterruptionOptions.shouldResume`. Playback resumes when
    /// the listener still wants it and either the system allows it or the listener pressed Play meanwhile.
    func interruptionEnded(shouldResume: Bool) {
        guard isInterrupted else { return }
        isInterrupted = false
        let resume = wantsToPlay && (shouldResume || playRequestedDuringInterruption)
        playRequestedDuringInterruption = false
        if resume {
            self.resume()
        } else if wantsToPlay {
            // The system says not to resume (e.g. another app kept audio): stay paused until the listener acts.
            wantsToPlay = false
            publishNowPlaying()
        }
    }

    /// Headphones unplugged or a Bluetooth route went away: pause, as the system's own players do.
    func outputDeviceBecameUnavailable() {
        guard wantsToPlay else { return }
        commandRevision += 1
        halt()
        saveSession()
    }

    // MARK: - Loading and media events

    /// Loads `queue[index]`, or matches it first when it is a placeholder. `newSelection` is false for a reload of
    /// the same selection (a retry, Play after a failure or a restore), which keeps its play and library fallback.
    /// Only an automatic retry (`isRetry`) keeps the track's retry count.
    private func load(index: Int, resumeAt position: Double? = nil, fresh: String? = nil, isRetry: Bool = false,
                      newSelection: Bool = true) {
        cancelRetry()
        cancelMatch()
        if !isRetry {
            retryCount = 0
        }
        if newSelection {
            closeListen(skipped: true)
            selection += 1
            libraryCopyFailed = false
            savedCopyStep = .file
        }
        listen?.resetBaseline()
        clearSeekFence()
        queueState.select(index)
        guard let entry = queueState.current else { return }
        let track = entry.track
        isReady = false
        needsReload = false
        reloadNeedsFreshURL = false
        failedLoad = nil
        let resume = position.flatMap { $0 > 0 ? $0 : nil }
        pendingSeek = resume
        elapsed = resume ?? 0
        duration = Self.finite(track.duration)
        status = .loading
        if track.isPlaceholder {
            activeLoad = nil
            loadedSavedCopyStep = nil
            isStreamingLibraryCopy = false
            engine.stop()
            publishNowPlaying()
            match(entry)
            return
        }
        let asksForSavedCopy = StreamPolicy.asksForSavedCopy(track, policy: policy)
        let savedStep = asksForSavedCopy ? savedCopyStep : .done
        let isRetired = TrackID.retiredNames[track.sourceKey] != nil
        var streamID = StreamPolicy.streamID(for: track, policy: policy, libraryCopyFailed: libraryCopyFailed)
        if asksForSavedCopy, savedStep == .done, isRetired {
            // A retired provider's song had its file and its copy tried: its own id would only serve the file again.
            streamID = nil
        } else if streamID == nil, savedStep != .done, !isRetired, track.kept == true || track.libraryID != nil {
            // Its source is off on the server, but a saved copy plays without it; the server answers 404 otherwise.
            streamID = track.id
        }
        guard let streamID else {
            // Nothing may stream it: its source is off on the server, or a retired provider's song has no saved copy
            // to play. Say so, load nothing.
            activeLoad = nil
            loadedSavedCopyStep = nil
            isStreamingLibraryCopy = false
            engine.stop()
            wantsToPlay = false
            needsReload = true
            status = .failed(TrackID.retiredNames[track.sourceKey].map {
                "Reef no longer plays songs from \($0), and no saved copy of this one is available. Skip it."
            } ?? "This song's source is turned off on the server. Turn it on in Reef's settings, or skip it.")
            publishNowPlaying()
            return
        }
        startStream(streamID, of: track, fresh: fresh, savedStep: savedStep)
    }

    /// Hands `streamID` to the engine as the current load, asking for `track`'s saved copy first per `savedStep`.
    private func startStream(_ streamID: String, of track: Track, fresh: String?, savedStep: SavedCopyStep) {
        loadCounter += 1
        let id = MediaLoadID(rawValue: loadCounter)
        activeLoad = id
        isStreamingLibraryCopy = streamID != track.id
        loadedSavedCopyStep = savedStep == .done ? nil : savedStep
        engine.load(api.streamURL(for: streamID, fresh: fresh, saved: savedStep == .done ? nil : track.id,
                                  skipSavedFile: savedStep == .library), id: id)
        publishNowPlaying()
    }

    /// Makes `index` current without loading it: paused, at `position`, loaded by the next Play.
    private func prepare(index: Int, at position: Double = 0) {
        cancelRetry()
        cancelMatch()
        closeListen(skipped: true)
        selection += 1
        libraryCopyFailed = false
        savedCopyStep = .file
        retryCount = 0
        queueState.select(index)
        activeLoad = nil
        isReady = false
        failedLoad = nil
        pendingSeek = nil
        clearSeekFence()
        needsReload = true
        reloadNeedsFreshURL = false
        loadedSavedCopyStep = nil
        isStreamingLibraryCopy = false
        engine.stop()
        wantsToPlay = false
        playRequestedDuringInterruption = false
        elapsed = position
        duration = Self.finite(queueState.current?.track.duration)
        status = .paused
        publishNowPlaying()
    }

    /// Looks the placeholder up with `/api/match`, swaps the occurrence for the song in place (queue and shuffle
    /// snapshot) and plays it from the latest position asked for. A late answer (another selection, a Pause, another server) is dropped. Not found
    /// or a failed lookup leaves the row failed with what to do; nothing is skipped automatically.
    private func match(_ entry: QueueEntry) {
        let api = self.api
        let selection = self.selection
        let placeholder = entry.track
        matchTask = Task { [weak self] in
            let outcome: Result<MatchResult, any Error>
            do {
                outcome = .success(try await api.match(placeholder))
            } catch {
                outcome = .failure(error)
            }
            guard let self, !Task.isCancelled, self.selection == selection, self.api.server == api.server,
                  self.currentEntry?.id == entry.id else { return }
            self.matchTask = nil
            switch outcome {
            case .success(let result):
                _ = self.queueState.replaceTrack(of: entry.id, with: result.track)
                self.saveSession()
                guard let index = self.queueState.currentIndex else { return }
                // Where the listener wants to be now: the resume point, or a seek made while matching.
                self.load(index: index, resumeAt: self.pendingSeek ?? self.elapsed, isRetry: true, newSelection: false)
            case .failure(let error):
                let title = placeholder.title.isEmpty ? "This song" : "“\(placeholder.title)”"
                let message = (error as? ReefAPIError)?.status == 404
                    ? "\(title) wasn't found. Skip it or remove it from the queue."
                    : "Couldn't look up \(title). \(ReefAPIError.message(for: error))"
                self.wantsToPlay = false
                self.needsReload = true
                self.status = .failed(message)
                self.publishNowPlaying()
            }
        }
    }

    private func handle(_ event: MediaEvent, from id: MediaLoadID) {
        // Stale callbacks (a replaced item) and anything after this load's failure are dropped.
        guard id == activeLoad, id != failedLoad else { return }
        switch event {
        case .ready(let reported):
            isReady = true
            if let reported = Self.finite(reported) {
                duration = reported
            }
            if let target = pendingSeek {
                pendingSeek = nil
                seekEngine(to: target)
            }
            if wantsToPlay, !isInterrupted {
                startEngine()
            } else {
                status = .paused
                publishNowPlaying()
            }
        case .playing:
            guard wantsToPlay, !isInterrupted else {
                // Audio started without the listener asking (or during an interruption): honour the pause.
                engine.pause()
                return
            }
            beginListenIfNeeded()
            if status != .playing {
                status = .playing
                publishNowPlaying()
            }
        case .waiting:
            listen?.resetBaseline()
            if wantsToPlay, !isInterrupted, status == .playing || status == .loading {
                status = .buffering
                publishNowPlaying()
            }
        case .progress(let seconds):
            // Before ready the position is the requested one (start or resume point), not the player's.
            guard isReady, seconds.isFinite, seconds >= 0 else { return }
            elapsed = seconds
            countListening(at: seconds)
            if status == .playing, clock.uptime - lastProgressSave >= Self.sessionSaveInterval {
                saveSession()
            }
        case .seekCompleted:
            seeksInFlight = max(0, seeksInFlight - 1)
            if seeksInFlight == 0 {
                // The next progress is the first from after the jump: it starts a new baseline.
                listen?.resetBaseline()
            }
        case .ended:
            trackEnded()
        case .failed(let message):
            trackFailed(message)
        }
    }

    private func startEngine() {
        do {
            try audioSession.activate()
        } catch {
            // The session may still play (e.g. it was already active); the engine reports a real failure.
            Log.playback.error("Audio session activation failed: \(error.localizedDescription, privacy: .public)")
        }
        engine.play()
        if status != .playing {
            status = .buffering
        }
        publishNowPlaying()
    }

    private func trackEnded() {
        closeListen(skipped: false)
        if let next = queueState.automaticNextIndex {
            // Repeat-one plays the same row again: a new play of it.
            load(index: next)
            saveSession()
            return
        }
        // End of the queue: stop on the last track, rewound so Play starts it again; never wrap around.
        wantsToPlay = false
        engine.pause()
        seekEngine(to: 0)
        elapsed = 0
        status = .paused
        publishNowPlaying()
        saveSession()
    }

    /// Reloads the same track after 1, 2 and 4 seconds, resuming where it failed. Pause, another track or another
    /// server cancels the wait. After the last retry the track stays failed: there is no automatic skip. A failed
    /// library copy makes the retries stream the track's own id (once per selection, within the same budget).
    private func trackFailed(_ message: String) {
        cancelRetry()
        isReady = false
        needsReload = true
        reloadNeedsFreshURL = true
        failedLoad = activeLoad
        listen?.resetBaseline()
        // Each step is given up once per selection: the file (whatever the server sent for it), then the library copy
        // (the server's, or the `nd:` path), then the path alone. Nothing goes back, so the same bytes never loop.
        switch loadedSavedCopyStep {
        case .file:
            savedCopyStep = .library
        case .library:
            savedCopyStep = .done
            if isStreamingLibraryCopy {
                libraryCopyFailed = true
            }
        case .done, nil:
            if isStreamingLibraryCopy {
                libraryCopyFailed = true
            }
        }
        Log.playback.error("Stream failed (retry \(self.retryCount)): \(message, privacy: .public)")
        guard wantsToPlay, let delay = retryPolicy.delay(beforeAttempt: retryCount + 1) else {
            wantsToPlay = false
            engine.pause()
            status = .failed(message)
            publishNowPlaying()
            return
        }
        retryCount += 1
        status = .retrying(attempt: retryCount)
        publishNowPlaying()
        let resumeAt = elapsed
        let loadThatFailed = activeLoad
        retryTask = Task { [weak self, sleeper] in
            do {
                try await sleeper.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.activeLoad == loadThatFailed, let index = self.currentIndex else {
                return
            }
            self.load(index: index, resumeAt: resumeAt, fresh: Self.freshToken(), isRetry: true, newSelection: false)
        }
    }

    /// Outside the system's own `ended` notification (which iOS doesn't promise), getting the session back is
    /// the signal that an interruption is over: activation succeeding ends it, failing keeps it.
    private func reclaimSessionIfInterrupted() {
        guard isInterrupted else { return }
        do {
            try audioSession.activate()
            isInterrupted = false
            playRequestedDuringInterruption = false
        } catch {
            Log.playback.info("Still interrupted: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    /// Seeks the loaded item; listening holds until the engine says the seek is done.
    private func seekEngine(to seconds: Double) {
        seeksInFlight += 1
        listen?.resetBaseline()
        engine.seek(to: seconds)
    }

    /// A new item: completions of the old one's seeks arrive with its load id and are dropped.
    private func clearSeekFence() {
        seeksInFlight = 0
    }

    private func cancelMatch() {
        matchTask?.cancel()
        matchTask = nil
    }

    /// Forgets the queue and everything about the current load (no session write).
    private func reset() {
        cancelRetry()
        cancelMatch()
        activeLoad = nil
        isReady = false
        isInterrupted = false
        playRequestedDuringInterruption = false
        needsReload = false
        reloadNeedsFreshURL = false
        failedLoad = nil
        pendingSeek = nil
        clearSeekFence()
        libraryCopyFailed = false
        savedCopyStep = .file
        loadedSavedCopyStep = nil
        isStreamingLibraryCopy = false
        selection += 1
        engine.stop()
        queueState = PlaybackQueue()
        wantsToPlay = false
        status = .idle
        elapsed = 0
        duration = nil
        retryCount = 0
        nowPlaying.publish(nil)
    }

    // MARK: - Listening

    private func beginListenIfNeeded() {
        guard let track = currentTrack, !track.isPlaceholder else { return }
        if listen == nil {
            listen = ListenRecord(track: track, api: api, startedAt: clock.now)
        }
        if isStreamingLibraryCopy {
            listen?.viaLibrary = true
        }
    }

    /// Adds what was heard since the last progress, only while audio really plays the current load.
    private func countListening(at position: Double) {
        guard let listen else { return }
        guard status == .playing, wantsToPlay, !isInterrupted, pendingSeek == nil, seeksInFlight == 0 else {
            listen.resetBaseline()
            return
        }
        listen.advance(to: position, at: clock.uptime)
        if policy?.reportsPersonalization == true {
            listens?.personalize(listen, position: position)
        }
    }

    /// The selection's play is over: report it (to the server it played on) and forget it.
    /// Playback stopped without the play ending (Pause, an interruption, the output device going away), and the app
    /// may be suspended or ended next: report the play so far under background time. The same record goes on if
    /// playback resumes, so its later reports update the same entry (id + `started_at`).
    private func checkpointListen() {
        listens?.checkpoint(listen, at: clock.now)
    }

    private func closeListen(skipped: Bool) {
        guard let listen else { return }
        self.listen = nil
        listens?.report(listen, skipped: skipped, at: clock.now)
    }

    // MARK: - Publishing

    private func saveSession() {
        guard let sessionStore else { return }
        lastProgressSave = clock.uptime
        let session = queueState.entries.isEmpty ? nil : PlaybackSession(queue: queueState, position: elapsed)
        sessionStore.save(session, for: api.server)
    }

    private func publishNowPlaying() {
        guard let track = currentTrack else {
            nowPlaying.publish(nil)
            return
        }
        nowPlaying.publish(NowPlayingSnapshot(
            title: track.title.isEmpty ? "Untitled" : track.title,
            artist: track.artist,
            album: track.album,
            artworkURL: api.artworkURL(for: track.id, size: NowPlayingSnapshot.artworkSize),
            artworkIdentity: .track(track),
            duration: duration,
            elapsed: elapsed,
            rate: status == .playing ? 1 : 0,
            hasPrevious: hasPrevious,
            hasNext: hasNext,
            canSeek: canSeek
        ))
    }

    private static func finite(_ seconds: Double?) -> Double? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// A new token per reload, so the server evicts its cached upstream URL once (see `ReefAPI.streamURL`).
    private static func freshToken() -> String {
        String(UUID().uuidString.prefix(12)).lowercased()
    }
}

/// Shuffle's randomness: the system's, or a fixed sequence (SplitMix64) when tests give a seed.
struct PlaybackRandom: RandomNumberGenerator {
    private var state: UInt64?

    init(seed: UInt64?) {
        state = seed
    }

    mutating func next() -> UInt64 {
        guard var state else {
            var system = SystemRandomNumberGenerator()
            return system.next()
        }
        state &+= 0x9E37_79B9_7F4A_7C15
        self.state = state
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
