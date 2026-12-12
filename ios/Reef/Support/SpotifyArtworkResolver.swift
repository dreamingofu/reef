import Foundation
import Observation

/// Which Spotify art (if any) the current server vouches for, per song, album or artist. One per app; the images
/// themselves go through `ArtworkLoader` like every other cover.
///
/// - Lookups are shared: one request per identity at a time, however many views ask, and a view that goes away
///   never cancels or retires a lookup another view still waits for. At most `maxConcurrent` requests run at once
///   (the server's own limit) and at most `maxPending` identities wait or run; past that a view simply keeps its
///   cover. Guesses (art that may show next) and background checks run one at a time, after every view's lookup, and
///   give up their place to one. Nothing is polled.
/// - Answers are kept within `maxEntries`: a miss in memory for `missLifetime`; a match for `matchLifetime`, across
///   launches too (`ArtworkIndex`: its Spotify id and image under a digest, never a name or the server). A match
///   older than `freshLifetime` still shows, and is asked about again in the background the first time it is used: a
///   miss then forgets it, and `spotify_off` (or a source list without Spotify) erases the server's matches.
/// - `epoch` advances when the server changes (A → B → A included), when Spotify is switched off (the server says
///   `spotify_off`, or this server's source list has no Spotify), and when it comes back. Everything known is then
///   forgotten, a lookup still running for the old epoch never fills the new one, and views drop Spotify art they
///   show. Nothing a view's own lookup does can advance it more than once (an `off` answer stops further lookups).
/// - `busy`, `spotify_unavailable` and transport failures pause new lookups for a short while and change nothing
///   already known; a server without the route (any other 404) is left alone for `unsupportedPause`.
@MainActor
@Observable
final class SpotifyArtworkResolver {
    struct Limits: Sendable {
        var maxEntries = 512
        var maxPending = 64
        var maxConcurrent = 2
        /// Guesses and background checks waiting or running.
        var maxGuesses = 16
        /// A match is used without asking again for this long...
        var freshLifetime: TimeInterval = 30 * 60
        /// ...and kept for this long.
        var matchLifetime: TimeInterval = 7 * 24 * 60 * 60
        var missLifetime: TimeInterval = 10 * 60
        var unavailablePause: TimeInterval = 30
        var unsupportedPause: TimeInterval = 10 * 60
        var offPause: TimeInterval = 10 * 60
    }

    /// What a lookup gives a view.
    enum Lookup: Equatable, Sendable {
        case match(SpotifyArtworkMatch)
        /// No confident match: the view's own cover is the right one.
        case miss
        /// Not known right now (paused, too many waiting, offline, cancelled, or the epoch moved on): keep what shows.
        case unknown
    }

    /// Whether this server's source list allows Spotify: off when the loaded list has no Spotify row, unknown
    /// (ask the server) while it isn't loaded.
    enum SourceGate: Equatable, Sendable {
        case allowed
        case off
    }

    private struct Key: Hashable {
        let namespace: String
        let identity: ArtworkIdentity
    }

    private struct Entry {
        let lookup: Lookup
        /// Asked about again once used after this.
        let fresh: Date
        let expires: Date
    }

    /// A kept match: what can't be had from the identity itself.
    private struct Kept: Codable, Sendable {
        let kind: String
        let id: String
        let image: String
    }

    private struct Waiter {
        let priority: ArtworkPriority
        let continuation: CheckedContinuation<Lookup, Never>
    }

    /// One shared request. Its waiters are resumed once, when it ends or when they are cancelled.
    @MainActor
    private final class Flight {
        let key: Key
        let epoch: Int
        /// A background check of a match that still shows: it runs without anyone waiting.
        let isCheck: Bool
        var started = false
        var waiters: [Int: Waiter] = [:]
        var isForAView: Bool { waiters.values.contains { $0.priority == .visible } }

        init(key: Key, epoch: Int, isCheck: Bool = false) {
            self.key = key
            self.epoch = epoch
            self.isCheck = isCheck
        }
    }

    /// Advances whenever what was known stops counting; views reload when it does.
    private(set) var epoch = 0
    /// False while Spotify is known to be off on this server: views show their own covers and nothing is asked.
    private(set) var isAvailable = true

    @ObservationIgnored private let api: @MainActor () -> ReefAPI?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let limits: Limits
    @ObservationIgnored private let kept: ArtworkIndex<Kept>
    @ObservationIgnored private var entries: [Key: Entry] = [:]
    @ObservationIgnored private var order: [Key] = []
    @ObservationIgnored private var flights: [Key: Flight] = [:]
    @ObservationIgnored private var queue: [Flight] = []
    /// Requests running, across epochs: an old epoch's request still counts against the server's limit.
    @ObservationIgnored private var running = 0
    @ObservationIgnored private var pausedUntil: Date?
    @ObservationIgnored private var offUntil: Date?
    @ObservationIgnored private var gate = SourceGate.allowed
    @ObservationIgnored private var nextWaiter = 0

    init(api: @escaping @MainActor () -> ReefAPI?, limits: Limits = Limits(), disk: ArtworkDiskCache? = nil,
         now: @escaping @MainActor () -> Date = { Date() }) {
        self.api = api
        self.limits = limits
        self.now = now
        kept = ArtworkIndex(table: "spotify", disk: disk, maxRows: limits.maxEntries, maxAge: limits.matchLifetime,
                            now: now) { Self.isValid($0) }
        kept.select(api().map(Self.namespace))
    }

    /// Writes the matches learned since the last write (the app is leaving the foreground).
    func flush() async {
        await kept.flush()
    }

    // MARK: - Lookups

    /// A match already known for `identity`, if any, without waiting (an old one is checked in the background).
    func cached(_ identity: ArtworkIdentity) -> SpotifyArtworkMatch? {
        guard checkAvailable(), let api = api(), case .match(let match) = entry(Key(namespace: Self.namespace(api),
                                                                                  identity: identity))
        else { return nil }
        return match
    }

    /// What Spotify art the server vouches for `identity`, for a view or as a guess. Cancelling the caller returns
    /// `.unknown` at once and leaves the shared request to the other waiters.
    func lookup(_ identity: ArtworkIdentity, priority: ArtworkPriority = .visible) async -> Lookup {
        guard checkAvailable(), let api = api() else { return .unknown }
        let key = Key(namespace: Self.namespace(api), identity: identity)
        if let known = entry(key) {
            return known
        }
        guard !isPaused, !Task.isCancelled else { return .unknown }
        let flight: Flight
        if let shared = flights[key] {
            flight = shared
        } else {
            guard hasRoom(for: priority) else { return .unknown }
            flight = Flight(key: key, epoch: epoch)
            flights[key] = flight
            queue.append(flight)
        }
        nextWaiter += 1
        let waiter = nextWaiter
        // The continuation is registered synchronously, before any cancellation hop can run.
        let lookup = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                flight.waiters[waiter] = Waiter(priority: priority, continuation: continuation)
                pump()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(waiter, of: flight)
            }
        }
        return lookup
    }

    /// Room for one more identity: a guess only within its own bound, a view also in the place of the latest guess.
    private func hasRoom(for priority: ArtworkPriority) -> Bool {
        if priority == .speculative {
            return flights.count < limits.maxPending && flights.values.count { !$0.isForAView } < limits.maxGuesses
        }
        guard flights.count >= limits.maxPending else { return true }
        guard let index = queue.lastIndex(where: { !$0.isForAView }) else { return false }
        finish(queue.remove(at: index), with: .unknown)
        return true
    }

    /// Asks again about a match that is getting old; it goes on showing meanwhile.
    private func check(_ key: Key) {
        guard !isPaused, flights[key] == nil, hasRoom(for: .speculative) else { return }
        let flight = Flight(key: key, epoch: epoch, isCheck: true)
        flights[key] = flight
        queue.append(flight)
        pump()
    }

    private func cancel(_ waiter: Int, of flight: Flight) {
        // Already answered: nothing to do.
        guard let left = flight.waiters.removeValue(forKey: waiter) else { return }
        left.continuation.resume(returning: .unknown)
        // A request nobody waits for that hasn't started is dropped; one already running finishes for the cache.
        if !flight.started, flight.waiters.isEmpty, !flight.isCheck {
            queue.removeAll { $0 === flight }
            if flights[flight.key] === flight {
                flights[flight.key] = nil
            }
        }
    }

    /// The next request to start: the oldest a view waits for, else, with nothing running, the oldest guess.
    private var nextInQueue: Int? {
        guard running < limits.maxConcurrent else { return nil }
        if let index = queue.firstIndex(where: \.isForAView) { return index }
        return running == 0 && !queue.isEmpty ? 0 : nil
    }

    /// Starts waiting requests while there is room.
    private func pump() {
        while let index = nextInQueue {
            let flight = queue.remove(at: index)
            guard flight.epoch == epoch, isAvailable, !isPaused, let api = api(),
                  Self.namespace(api) == flight.key.namespace
            else {
                finish(flight, with: .unknown)
                continue
            }
            if flight.waiters.isEmpty, !flight.isCheck {
                // Every waiter left before it started.
                finish(flight, with: .unknown)
                continue
            }
            flight.started = true
            running += 1
            let identity = flight.key.identity
            Task { [weak self] in
                let answer: SpotifyArtworkAnswer
                do {
                    answer = try await api.spotifyArtwork(for: identity)
                } catch {
                    answer = .unavailable
                }
                self?.complete(flight, answer: answer)
            }
        }
    }

    private func complete(_ flight: Flight, answer: SpotifyArtworkAnswer) {
        running -= 1
        var lookup = Lookup.unknown
        if flight.epoch == epoch {
            let moment = now()
            switch answer {
            case .match(let match):
                lookup = .match(match)
                remember(match, for: flight.key, at: moment)
                if flight.key.namespace == kept.namespace {
                    kept.set(Kept(kind: match.kind.rawValue, id: match.id, image: match.imageURL.absoluteString),
                             for: Self.parts(flight.key.identity))
                }
            case .noMatch:
                lookup = .miss
                let expires = moment.addingTimeInterval(limits.missLifetime)
                remember(Entry(lookup: .miss, fresh: expires, expires: expires), for: flight.key)
                if flight.key.namespace == kept.namespace {
                    kept.remove(Self.parts(flight.key.identity))
                }
            case .busy(let seconds):
                pause(until: moment.addingTimeInterval(TimeInterval(seconds)))
            case .unavailable:
                pause(until: moment.addingTimeInterval(limits.unavailablePause))
            case .unsupported:
                pause(until: moment.addingTimeInterval(limits.unsupportedPause))
            case .off:
                offUntil = moment.addingTimeInterval(limits.offPause)
            }
        }
        finish(flight, with: lookup)
        if case .off = answer, flight.epoch == epoch {
            kept.removeAll()
            invalidate()
            isAvailable = false
        }
        pump()
    }

    /// Answers every waiter and retires the flight (only if it is still the one for its key).
    private func finish(_ flight: Flight, with lookup: Lookup) {
        if flights[flight.key] === flight {
            flights[flight.key] = nil
        }
        let waiters = flight.waiters
        flight.waiters = [:]
        for waiter in waiters.values {
            waiter.continuation.resume(returning: lookup)
        }
    }

    // MARK: - Changes

    /// The server changed: forget everything (A → B → A included) and take up what is kept for the new one.
    func serverDidChange() {
        kept.select(api().map(Self.namespace))
        gate = .allowed
        offUntil = nil
        pausedUntil = nil
        invalidate()
        isAvailable = true
    }

    /// This server's source list changed: Spotify art counts only while the list allows it.
    func sourcesDidChange(_ newGate: SourceGate) {
        let wasAvailable = isAvailable
        gate = newGate
        if newGate == .allowed {
            // A fresh list that has Spotify again is the owner turning it on: ask again.
            offUntil = nil
        }
        if newGate == .off {
            kept.removeAll()
        }
        let available = currentlyAvailable
        guard available != wasAvailable else { return }
        invalidate()
        isAvailable = available
    }

    /// Forgets every answer and every waiting lookup; running requests finish without filling the new epoch.
    private func invalidate() {
        epoch += 1
        entries = [:]
        order = []
        let waiting = Array(flights.values)
        flights = [:]
        queue = []
        for flight in waiting {
            finish(flight, with: .unknown)
        }
    }

    /// Whether lookups may run now: `isAvailable`, after letting an `off` answer's pause run out (never while the
    /// source list has no Spotify). Views ask this on every fresh show.
    func available() -> Bool {
        checkAvailable()
    }

    private func checkAvailable() -> Bool {
        if !isAvailable, currentlyAvailable {
            offUntil = nil
            isAvailable = true
        }
        return isAvailable
    }

    private var currentlyAvailable: Bool {
        if gate == .off { return false }
        if let offUntil, offUntil > now() { return false }
        return true
    }

    private var isPaused: Bool {
        guard let pausedUntil else { return false }
        if pausedUntil > now() { return true }
        self.pausedUntil = nil
        return false
    }

    private func pause(until date: Date) {
        pausedUntil = max(pausedUntil ?? date, date)
    }

    // MARK: - Memory

    /// What is known about `key`: in memory, else a match kept from an earlier launch.
    private func entry(_ key: Key) -> Lookup? {
        if let entry = entries[key], entry.expires <= now() {
            entries[key] = nil
            order.removeAll { $0 == key }
        }
        if entries[key] == nil, key.namespace == kept.namespace, let row = kept.row(Self.parts(key.identity)),
           let match = Self.match(row.value, for: key.identity) {
            remember(match, for: key, at: row.date)
        }
        guard let entry = entries[key] else { return nil }
        if let index = order.lastIndex(of: key), index != order.count - 1 {
            order.remove(at: index)
            order.append(key)
        }
        if entry.fresh <= now() {
            check(key)
        }
        return entry.lookup
    }

    private func remember(_ match: SpotifyArtworkMatch, for key: Key, at moment: Date) {
        remember(Entry(lookup: .match(match), fresh: moment.addingTimeInterval(limits.freshLifetime),
                       expires: moment.addingTimeInterval(limits.matchLifetime)), for: key)
    }

    private func remember(_ entry: Entry, for key: Key) {
        if entries[key] != nil {
            order.removeAll { $0 == key }
        }
        entries[key] = entry
        order.append(key)
        while order.count > limits.maxEntries {
            entries[order.removeFirst()] = nil
        }
    }

    // MARK: - Kept matches

    /// What a kept match is found by: everything the lookup sends.
    private static func parts(_ identity: ArtworkIdentity) -> [String?] {
        [identity.kind.rawValue, identity.title, identity.artist, identity.album, identity.duration.map(String.init),
         identity.spotifyID]
    }

    private static func isValid(_ kept: Kept) -> Bool {
        ArtworkIdentity.Kind(rawValue: kept.kind) != nil && ArtworkIdentity.spotifyID(kept.id) != nil
            && SpotifyArtworkMatch.imageURL(kept.image) != nil
    }

    /// The match again, named by the identity it is for; nil when it isn't one of the asked kind (and id).
    private static func match(_ kept: Kept, for identity: ArtworkIdentity) -> SpotifyArtworkMatch? {
        guard kept.kind == identity.kind.rawValue, identity.spotifyID == nil || identity.spotifyID == kept.id else {
            return nil
        }
        return SpotifyArtworkMatch(kind: identity.kind, id: kept.id, title: identity.title,
                                   artist: identity.artist ?? identity.title, image: kept.image)
    }

    private static func namespace(_ api: ReefAPI) -> String {
        api.server.baseURL.absoluteString
    }
}
