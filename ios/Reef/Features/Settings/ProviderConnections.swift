import Foundation
import Observation

/// Retired with those services (2026-12-12): the app no longer creates, shows or calls any of this; it stays for its
/// isolated tests.
///
/// Settings › Services: the four provider services, TIDAL's Connect (its official sign-in, through the owner's own
/// Reef server), Sign In Again, Cancel and Disconnect, and the setup the other three still need on the server. One
/// per app.
///
/// Every operation is bound to the server it started on and to `generation`, which grows on every server change
/// (so A → B → A is a new generation even though the address is the same again). An answer is applied only while
/// both still hold. A Connect first reads the server's fresh status (`ReefAPI.startConnection`): no POST unless its
/// row is marked `reef-direct-v1`, can sign in, and this Connect is still current. Its sign-in is a single-use
/// `PendingConnect`: the callback is checked (strict shape, the provider and state of that one pending object,
/// expiry, server, generation) and consumed before the code is sent, and only to the server the Connect started on;
/// TIDAL's error callback cancels that exact sign-in instead. Nothing here opens a page by itself: only an explicit
/// Connect or Sign In Again does. The code is never stored, logged or shown.
@MainActor
@Observable
final class ProviderConnections {
    enum Phase: Equatable, Sendable {
        case idle, starting, verifying, completing, cancelling, disconnecting
    }

    /// The Connect waiting for its callback.
    struct PendingConnect {
        let key: ProviderKey
        /// Bound to the server the Connect started on: the code or a Cancel only ever goes there.
        let api: ReefAPI
        let generation: Int
        let attempt: Int
        let state: String
        let expiry: Date
    }

    private struct Cleanup {
        let key: ProviderKey
        let server: ServerAddress
        let task: Task<Void, Never>
    }

    private(set) var list: LoadState<[ProviderConnection]> = .idle
    private(set) var phases: [ProviderKey: Phase] = [:]
    /// The last failure per service, shown under its row.
    private(set) var messages: [ProviderKey: String] = [:]
    /// The service whose Connect is in progress; one at a time, until its Cancel has answered too.
    private(set) var busyKey: ProviderKey?
    /// The service whose sign-in waits for its callback (the manual link field shows for it).
    private(set) var awaitingKey: ProviderKey?
    /// The callback link the owner pasted. Cleared on submit, Cancel, server change and when Settings closes.
    var manualCallback = ""
    private(set) var manualMessage: String?

    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private(set) var pending: PendingConnect?
    @ObservationIgnored private var listServer: ServerAddress?
    @ObservationIgnored private var listGeneration = 0
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var attempt: Int?
    @ObservationIgnored private var browserTask: Task<Void, Never>?
    @ObservationIgnored private var cleanups: [Int: Cleanup] = [:]
    @ObservationIgnored private var cleanupIDs = 0
    @ObservationIgnored private let catalog: SourceCatalog
    @ObservationIgnored private let currentServer: @MainActor () -> ServerAddress
    @ObservationIgnored private let now: @MainActor () -> Date
    /// Asks the same server what playback may do now (`AppDependencies`: the stream policy), after the source list
    /// was refreshed for a Connect, a Disconnect or the owner's Refresh. Only while that server and generation hold.
    @ObservationIgnored var sourcesChanged: (@MainActor (ReefAPI) async -> Void)?
    /// UI fixtures and tests: the page opener used instead of the system sheet.
    @ObservationIgnored let authenticatorOverride: (any WebAuthenticating)?

    static let pendingLimit: TimeInterval = 600

    init(catalog: SourceCatalog, currentServer: @escaping @MainActor () -> ServerAddress,
         authenticator: (any WebAuthenticating)? = nil, now: @escaping @MainActor () -> Date = { .now }) {
        self.catalog = catalog
        self.currentServer = currentServer
        self.authenticatorOverride = authenticator
        self.now = now
    }

    // MARK: - Reading

    func list(on server: ServerAddress) -> LoadState<[ProviderConnection]> {
        listServer == server ? list : .loading
    }

    func phase(_ key: ProviderKey) -> Phase {
        phases[key] ?? .idle
    }

    /// Loads once per server (again after a failure). Reading never connects.
    func load(using api: ReefAPI) async {
        if listServer == api.server, list == .loading || list.isLoaded { return }
        await fetchList(using: api, keepingList: false)
    }

    /// The owner's Refresh: the rows and the same server's source list (a source turned on in the web settings).
    func refresh(using api: ReefAPI) async {
        guard api.server == currentServer() else { return }
        let generation = self.generation
        await fetchList(using: api, keepingList: true)
        await refreshSources(using: api, generation: generation)
    }

    // MARK: - Connect

    /// The owner tapped Connect or Sign In Again: asks the server (after its fresh status check) for TIDAL's sign-in
    /// page and opens it.
    func connect(_ key: ProviderKey, using api: ReefAPI, authenticator: any WebAuthenticating) async {
        guard busyKey == nil, phase(key) == .idle, api.server == currentServer() else { return }
        let generation = self.generation
        attempts += 1
        let attempt = attempts
        self.attempt = attempt
        busyKey = key
        phases[key] = .starting
        messages[key] = nil
        manualMessage = nil
        // A Cancel still on its way to this server lands first: the host may hand the same challenge back.
        for cleanup in cleanups.values where cleanup.key == key && cleanup.server == api.server {
            await cleanup.task.value
        }
        guard isCurrent(attempt, generation, api) else { return }
        let start: ConnectionStart
        do {
            start = try await api.startConnection(key) { [weak self] in
                self?.isCurrent(attempt, generation, api) ?? false
            }
        } catch {
            guard isCurrent(attempt, generation, api) else { return }
            finish(key, message: Self.describe(error))
            if let refusal = error as? ConnectionRefusal, refusal.cameFromStatusCheck {
                // What the status check found (an older server, setup to do) replaces the shown rows.
                await fetchList(using: api, keepingList: true)
            }
            return
        }
        guard isCurrent(attempt, generation, api) else { return }
        apply(start.connection, on: api.server)
        if start.connection.connected {
            finish(key)
            await refreshSources(using: api, generation: generation)
            return
        }
        guard start.connection.state == .pending, let text = start.authURL, let state = start.state,
              let page = SessionGrant.verifiedAuthorizePage(text, state: state, for: key)
        else {
            finish(key, message: ConnectionRefusal.unverifiedPage(key).errorDescription)
            return
        }
        let limit = now().addingTimeInterval(Self.pendingLimit)
        let expiry = (try? Date(start.connection.pendingExpiresAt, strategy: .iso8601)).map { min($0, limit) } ?? limit
        pending = PendingConnect(key: key, api: api, generation: generation, attempt: attempt, state: state,
                                 expiry: expiry)
        phases[key] = .verifying
        awaitingKey = key
        let opener = authenticatorOverride ?? authenticator
        browserTask = Task { [weak self] in
            let outcome = await opener.authenticate(page)
            await self?.browserFinished(outcome, attempt: attempt)
        }
    }

    /// The owner pasted the callback link by hand (the page couldn't come back by itself).
    func submitManualCallback() async {
        let text = manualCallback
        manualCallback = ""
        guard let pending else {
            manualMessage = "No sign-in is waiting. Choose Connect first."
            return
        }
        await handleCallback(text, attempt: pending.attempt, manual: true)
    }

    /// The owner cancelled: the sign-in is dropped here at once, and on the server it started on (only that state,
    /// best effort). Until that Cancel answers, no other Connect starts. A Connect still in its status check sends
    /// nothing at all.
    func cancel(_ key: ProviderKey) {
        guard busyKey == key, phase(key) == .starting || phase(key) == .verifying else { return }
        let pending = pending
        browserTask?.cancel()
        browserTask = nil
        self.pending = nil
        attempt = nil
        awaitingKey = nil
        manualCallback = ""
        manualMessage = nil
        guard let pending, pending.key == key, pending.generation == generation else {
            // The start hadn't answered: its answer is dropped when it lands, and nothing more is sent.
            phases[key] = nil
            busyKey = nil
            return
        }
        cancelOnServer(pending)
    }

    /// Cancels `pending`'s exact state on the server it started on, keeping this service busy until that answers.
    private func cancelOnServer(_ pending: PendingConnect) {
        let key = pending.key
        phases[key] = .cancelling
        cleanupIDs += 1
        let id = cleanupIDs
        let task = Task { [weak self] in
            let answer = try? await pending.api.cancelPendingConnection(key, state: pending.state)
            self?.cleanupFinished(id, answer: answer, generation: pending.generation, server: pending.api.server)
        }
        cleanups[id] = Cleanup(key: key, server: pending.api.server, task: task)
    }

    // MARK: - Disconnect

    func disconnect(_ key: ProviderKey, using api: ReefAPI) async {
        guard busyKey != key, phase(key) == .idle, api.server == currentServer() else { return }
        let generation = self.generation
        phases[key] = .disconnecting
        messages[key] = nil
        do {
            let connection = try await api.disconnect(key)
            guard generation == self.generation, api.server == currentServer() else { return }
            apply(connection, on: api.server)
            phases[key] = nil
            await refreshSources(using: api, generation: generation)
        } catch {
            guard generation == self.generation, api.server == currentServer() else { return }
            phases[key] = nil
            messages[key] = Self.describe(error)
        }
    }

    // MARK: - Lifetime

    /// The server address changed: everything the old one said or was asked is dropped, and nothing more is sent
    /// for it (no code, no Cancel, no Disconnect).
    func serverDidChange() {
        generation += 1
        listGeneration += 1
        listServer = nil
        list = .idle
        pending = nil
        attempt = nil
        browserTask?.cancel()
        browserTask = nil
        busyKey = nil
        awaitingKey = nil
        phases = [:]
        messages = [:]
        manualCallback = ""
        manualMessage = nil
    }

    /// Settings closed: a pasted link doesn't outlive the screen it was typed on.
    func settingsDidClose() {
        manualCallback = ""
        manualMessage = nil
    }

    // MARK: - Plumbing

    private func isCurrent(_ attempt: Int, _ generation: Int, _ api: ReefAPI) -> Bool {
        self.attempt == attempt && self.generation == generation && currentServer() == api.server
    }

    private func browserFinished(_ outcome: WebAuthenticationOutcome, attempt: Int) async {
        guard self.attempt == attempt, let pending, pending.attempt == attempt else { return }
        switch outcome {
        case .callback(let url):
            await handleCallback(url.absoluteString, attempt: attempt, manual: false)
        case .cancelled:
            cancel(pending.key)
        case .failed:
            manualMessage = "\(pending.key.name) sign-in couldn't finish here. Paste the \(SessionGrant.redirectURI) "
                + "link it showed, or Cancel."
        }
    }

    private func handleCallback(_ text: String, attempt: Int, manual: Bool) async {
        guard let pending, pending.attempt == attempt, self.attempt == attempt else {
            manualMessage = "No sign-in is waiting. Choose Connect first."
            return
        }
        let callback: SessionGrant.Callback
        do {
            callback = try SessionGrant.parse(text)
        } catch {
            manualMessage = ConnectionRefusal.unusableCallback(pending.key).errorDescription
            return
        }
        let key = pending.key
        guard now() < pending.expiry else {
            finish(key, message: "The \(key.name) sign-in expired. Choose Connect again.")
            return
        }
        guard callback.state == pending.state else {
            manualMessage = "That link belongs to another sign-in."
            return
        }
        guard pending.generation == generation, pending.api.server == currentServer() else {
            finish(key)
            return
        }
        // Single use: consumed before anything is sent, so a second delivery finds nothing to complete.
        self.pending = nil
        awaitingKey = nil
        manualMessage = nil
        manualCallback = ""
        let browser = browserTask
        browserTask = nil
        if manual {
            browser?.cancel()
        }
        let code: String
        switch callback.outcome {
        case .denied(let denial):
            // TIDAL said no: that exact sign-in is cancelled on its server, and nothing is completed.
            self.attempt = nil
            messages[key] = denial.message(for: key)
            cancelOnServer(pending)
            return
        case .code(let value):
            code = value
        }
        phases[key] = .completing
        let connection: ProviderConnection
        do {
            connection = try await pending.api.completeConnection(key, state: callback.state, code: code)
        } catch {
            guard isCurrent(attempt, pending.generation, pending.api) else { return }
            finish(key, message: Self.describe(error))
            return
        }
        guard isCurrent(attempt, pending.generation, pending.api) else { return }
        apply(connection, on: pending.api.server)
        finish(key, message: connection.connected ? nil : "\(key.name) didn't connect. Try again.")
        await refreshSources(using: pending.api, generation: pending.generation)
    }

    /// The same server's source list, then (still that server and generation, also after A → B → A) its playback
    /// policy: what a Connect, a Disconnect or a source turned on changes.
    private func refreshSources(using api: ReefAPI, generation: Int) async {
        guard generation == self.generation, api.server == currentServer() else { return }
        await catalog.refresh(using: api)
        guard generation == self.generation, api.server == currentServer() else { return }
        await sourcesChanged?(api)
    }

    private func cleanupFinished(_ id: Int, answer: PendingCancelAnswer?, generation: Int, server: ServerAddress) {
        guard let cleanup = cleanups.removeValue(forKey: id) else { return }
        let key = cleanup.key
        guard generation == self.generation, busyKey == key, phase(key) == .cancelling else { return }
        if let answer, server == currentServer() {
            apply(answer.connection, on: server)
        }
        phases[key] = nil
        busyKey = nil
    }

    /// Ends the Connect of `key` (success or failure), keeping no pending state or pasted link.
    private func finish(_ key: ProviderKey, message: String? = nil) {
        phases[key] = nil
        busyKey = nil
        attempt = nil
        pending = nil
        awaitingKey = nil
        manualCallback = ""
        messages[key] = message
    }

    /// A row the server answered with: replaces the shown one (and outdates a list read still on its way).
    private func apply(_ connection: ProviderConnection, on server: ServerAddress) {
        guard listServer == server, case .loaded(var rows) = list else { return }
        listGeneration += 1
        rows.removeAll { $0.key == connection.key }
        rows.append(connection)
        list = .loaded(ProviderKey.allCases.compactMap { key in rows.first { $0.key == key } })
    }

    private func fetchList(using api: ReefAPI, keepingList: Bool) async {
        guard api.server == currentServer() else { return }
        listGeneration += 1
        let current = listGeneration
        let generation = self.generation
        if listServer != api.server || !keepingList || !list.isLoaded {
            list = .loading
        }
        listServer = api.server
        let result: LoadState<[ProviderConnection]>
        do {
            result = .loaded(try await api.connections())
        } catch {
            result = .failed(Self.describe(error))
        }
        guard current == listGeneration, generation == self.generation, listServer == api.server else { return }
        if case .failed = result, keepingList, list.isLoaded { return }
        list = result
    }

    /// An error as the Services section says it; a server without the routes yet gets an update hint.
    static func describe(_ error: any Error) -> String {
        switch error as? ReefAPIError {
        case .httpStatus(404), .httpStatus(405), .server(404, _, _), .server(405, _, _):
            return "This Reef server doesn't offer service connections yet. Update Reef on the server, then try again."
        default:
            return ReefAPIError.message(for: error)
        }
    }
}
