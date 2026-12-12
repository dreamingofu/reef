import Foundation
import Observation

/// Which Spotify art (if any) the current server vouches for, per song, album or artist. One per app; the images
/// themselves go through `ArtworkLoader` like every other cover.
///
/// - Lookups are shared: one request per identity at a time, however many views ask, and a view that goes away
///   never cancels or retires a lookup another view still waits for. At most `maxConcurrent` requests run at once
///   (the server's own limit) and at most `maxPending` identities wait or run; past that a view simply keeps its
///   cover. Nothing is polled.
/// - Answers are kept in memory only, within `maxEntries`: a match for `positiveLifetime`, a miss for
///   `missLifetime`. Never on disk.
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
        var positiveLifetime: TimeInterval = 30 * 60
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
        let expires: Date
    }

    /// One shared request. Its waiters are resumed once, when it ends or when they are cancelled.
    @MainActor
    private final class Flight {
        let key: Key
        let epoch: Int
        var started = false
        var waiters: [Int: CheckedContinuation<Lookup, Never>] = [:]

        init(key: Key, epoch: Int) {
            self.key = key
            self.epoch = epoch
        }
    }

    /// Advances whenever what was known stops counting; views reload when it does.
    private(set) var epoch = 0
    /// False while Spotify is known to be off on this server: views show their own covers and nothing is asked.
    private(set) var isAvailable = true

    @ObservationIgnored private let api: @MainActor () -> ReefAPI?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let limits: Limits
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

    init(api: @escaping @MainActor () -> ReefAPI?, limits: Limits = Limits(),
         now: @escaping @MainActor () -> Date = { Date() }) {
        self.api = api
        self.limits = limits
        self.now = now
    }

    // MARK: - Lookups

    /// A match already known for `identity`, if any (no request).
    func cached(_ identity: ArtworkIdentity) -> SpotifyArtworkMatch? {
        guard checkAvailable(), let api = api(), case .match(let match) = entry(Key(namespace: Self.namespace(api),
                                                                                  identity: identity))
        else { return nil }
        return match
    }

    /// What Spotify art the server vouches for `identity`. Cancelling the caller returns `.unknown` at once and
    /// leaves the shared request to the other waiters.
    func lookup(_ identity: ArtworkIdentity) async -> Lookup {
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
            guard flights.count < limits.maxPending else { return .unknown }
            flight = Flight(key: key, epoch: epoch)
            flights[key] = flight
            queue.append(flight)
        }
        nextWaiter += 1
        let waiter = nextWaiter
        // The continuation is registered synchronously, before any cancellation hop can run.
        let lookup = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                flight.waiters[waiter] = continuation
                pump()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(waiter, of: flight)
            }
        }
        return lookup
    }

    private func cancel(_ waiter: Int, of flight: Flight) {
        // Already answered: nothing to do.
        guard let continuation = flight.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: .unknown)
        // A request nobody waits for that hasn't started is dropped; one already running finishes for the cache.
        if !flight.started, flight.waiters.isEmpty {
            queue.removeAll { $0 === flight }
            if flights[flight.key] === flight {
                flights[flight.key] = nil
            }
        }
    }

    /// Starts waiting requests while there is room.
    private func pump() {
        while running < limits.maxConcurrent, !queue.isEmpty {
            let flight = queue.removeFirst()
            guard flight.epoch == epoch, isAvailable, !isPaused, let api = api(),
                  Self.namespace(api) == flight.key.namespace
            else {
                finish(flight, with: .unknown)
                continue
            }
            if flight.waiters.isEmpty {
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
                remember(.match(match), for: flight.key, until: moment.addingTimeInterval(limits.positiveLifetime))
            case .noMatch:
                lookup = .miss
                remember(.miss, for: flight.key, until: moment.addingTimeInterval(limits.missLifetime))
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
        for continuation in waiters.values {
            continuation.resume(returning: lookup)
        }
    }

    // MARK: - Changes

    /// The server changed: forget everything (A → B → A included).
    func serverDidChange() {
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

    private func entry(_ key: Key) -> Lookup? {
        guard let entry = entries[key] else { return nil }
        guard entry.expires > now() else {
            entries[key] = nil
            order.removeAll { $0 == key }
            return nil
        }
        if let index = order.lastIndex(of: key), index != order.count - 1 {
            order.remove(at: index)
            order.append(key)
        }
        return entry.lookup
    }

    private func remember(_ lookup: Lookup, for key: Key, until expires: Date) {
        if entries[key] != nil {
            order.removeAll { $0 == key }
        }
        entries[key] = Entry(lookup: lookup, expires: expires)
        order.append(key)
        while order.count > limits.maxEntries {
            entries[order.removeFirst()] = nil
        }
    }

    private static func namespace(_ api: ReefAPI) -> String {
        api.server.baseURL.absoluteString
    }
}
