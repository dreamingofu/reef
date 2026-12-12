import Foundation
import Testing
@testable import Reef

/// Settings › Services against a gated fake server: TIDAL's Connect (its status check, then its official sign-in), its
/// single-use pending sign-in, Cancel, TIDAL's error callback and Disconnect, and answers that land after the server
/// changed (A → B, A → B → A) or after a Cancel.
@MainActor
struct ProviderConnectionsTests {
    private let transport = GatedTransport()
    private let a = ServerAddress("http://a.test:5274")!
    private let b = ServerAddress("http://b.test:5274")!
    private let environment: MutableEnvironment
    private let catalog = SourceCatalog()
    private let web = FakeWebAuthenticator()
    private let model: ProviderConnections

    static let state = "5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea"
    static let newer = "NEWERstateNEWERstateNEWERstateNEWERstate001"
    static let other = "OTHERstateOTHERstateOTHERstateOTHERstate001"
    static let code = "code-abc.DEF_123~x"

    init() {
        let environment = MutableEnvironment(server: ServerAddress("http://a.test:5274")!)
        self.environment = environment
        model = ProviderConnections(catalog: catalog, currentServer: { environment.server },
                                    now: { environment.now })
    }

    private func api(_ server: ServerAddress) -> ReefAPI {
        ReefAPI(server: server, transport: transport)
    }

    private func host(_ server: ServerAddress) -> String {
        server.baseURL.host() ?? ""
    }

    // MARK: - Fixtures

    /// A direct server's row (`reef-direct-v1`), unless `marked` is false (an older server's).
    static func row(_ key: String, _ state: String, pendingExpires: String = "", marked: Bool = true) -> String {
        var fields = ""
        if marked {
            fields += #","connection_service":"reef-direct-v1""#
            if key == "td" {
                fields += #","authorization":"\#(state == "connected" ? "linked" : "none")","playback":"unverified""#
            }
        }
        return #"{"key":"\#(key)","name":"N","state":"\#(state)","connected":\#(state == "connected"),"expires_at":"","pending_expires_at":"\#(pendingExpires)"\#(fields)}"#
    }

    static func list(td: String = "not_connected", marked: Bool = true) -> String {
        #"{"connections":[\#(row("am", "connected", marked: marked)),\#(row("dz", "verification_required", marked: marked)),\#(row("qb", "not_connected", marked: marked)),\#(row("td", td, marked: marked))]}"#
    }

    static func page(_ state: String = state) -> String {
        FixtureServer.authorizePage(state: state)
    }

    static func started(_ state: String = state, page: String? = nil,
                        pendingExpires: String = "2099-01-01T00:00:00Z") -> String {
        #"{"connection":\#(row("td", "pending", pendingExpires: pendingExpires)),"auth_url":"\#(page ?? Self.page(state))","state":"\#(state)"}"#
    }

    static func answer(_ state: String) -> String {
        #"{"connection":\#(row("td", state))}"#
    }

    static func callback(state: String = state, code: String = code) -> String {
        "reef://provider-oauth/td?state=\(state)&code=\(code)"
    }

    static func denied(state: String = state, error: String = "access_denied") -> String {
        "reef://provider-oauth/td?error=\(error)&error_description=Go%20elsewhere&state=\(state)"
    }

    static let sources = #"[{"key":"yt","name":"YouTube","can_keep":true,"default":true}]"#
    static let sourcesWithTidal = #"[{"key":"yt","name":"YouTube","can_keep":true,"default":true},{"key":"sc","name":"SoundCloud","can_keep":false},{"key":"td","name":"TIDAL","can_keep":false,"requires_connection":true}]"#

    private func requests(_ method: String, _ path: String, on server: ServerAddress? = nil) -> [URLRequest] {
        transport.requests.filter { request in
            request.httpMethod == method && request.url?.path() == path
                && (server.map { request.url?.host() == host($0) } ?? true)
        }
    }

    private func body(_ request: URLRequest) -> [String: String] {
        (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]) ?? [:]
    }

    private func row(_ key: ProviderKey) -> ProviderConnection? {
        model.list(on: environment.server).value?.first { $0.key == key }
    }

    /// The catalog and the rows loaded on `server`.
    private func loadAll(on server: ServerAddress, list: String = list()) async {
        let sources = Task { await catalog.load(using: api(server)) }
        #expect(await transport.waitForRequests(transport.pendingCount + 1))
        #expect(transport.succeed(host: host(server), path: "/api/sources", body: Self.sources))
        await sources.value
        let rows = Task { await model.load(using: api(server)) }
        #expect(await transport.waitForRequests(transport.pendingCount + 1))
        #expect(transport.succeed(host: host(server), path: "/api/connections", body: list))
        await rows.value
    }

    /// What `AppDependencies.serverDidChange` does for these two.
    private func switchServer(to server: ServerAddress) {
        environment.server = server
        catalog.serverDidChange()
        model.serverDidChange()
    }

    /// Taps Connect for TIDAL on `server` and answers its fresh status check: the Connect POST is then on its way.
    private func startConnect(on server: ServerAddress, list: String = list()) async -> Task<Void, Never> {
        let task = Task { await model.connect(.td, using: api(server), authenticator: web) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: host(server), path: "/api/connections", body: list))
        #expect(await transport.waitForRequests(1))
        return task
    }

    /// Taps Connect for TIDAL on `server` and lets the start answer: the page is open and the sign-in pending.
    private func startVerification(on server: ServerAddress, state: String = state) async -> Task<Void, Never> {
        let opened = web.opened.count
        let task = await startConnect(on: server)
        #expect(transport.succeed(host: host(server), path: "/api/connections/td/connect", body: Self.started(state)))
        await task.value
        #expect(await eventually { web.opened.count == opened + 1 && web.waitingCount > 0 })
        #expect(model.phase(.td) == .verifying)
        return task
    }

    // MARK: - The round trip

    @Test func connectCallbackCompleteThenSameServerSourceRefresh() async throws {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        #expect(web.opened == [URL(string: Self.page())!])
        #expect(model.awaitingKey == .td && model.pending?.state == Self.state)

        web.finish(.callback(URL(string: Self.callback())!))
        #expect(await transport.waitForRequests(1))
        let complete = try #require(requests("POST", "/api/connections/td/complete", on: a).first)
        #expect(body(complete) == ["state": Self.state, "code": Self.code])
        #expect(complete.url?.query() == nil)  // the code travels in the body only
        #expect(model.pending == nil && model.phase(.td) == .completing)  // consumed before the answer

        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/complete", body: Self.answer("connected")))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sourcesWithTidal))
        #expect(await eventually { catalog.source("sc", on: a) != nil })
        #expect(catalog.source("td", on: a) == nil)  // retired: never offered, linked or not
        #expect(row(.td)?.state == .connected && model.phase(.td) == .idle && model.busyKey == nil)
        #expect(model.messages[.td] == nil && model.manualCallback.isEmpty)
        #expect(requests("GET", "/api/sources").count == 2 && transport.pendingCount == 0)
    }

    @Test func readingTheListNeverConnectsOrOpensAPage() async {
        await loadAll(on: a)
        let refresh = Task { await model.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sourcesWithTidal))
        await refresh.value
        #expect(transport.requests.allSatisfy { $0.httpMethod == "GET" })
        #expect(web.opened.isEmpty && model.pending == nil)
        // The Refresh button is how a source turned on in the web settings shows up without a server change.
        #expect(catalog.source("sc", on: a) != nil)
    }

    @Test func aServerWithoutTheRoutesSaysSoAndRetries() async {
        let load = Task { await model.load(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.fail(host: "a.test", path: "/api/connections", status: 404))
        await load.value
        guard case .failed(let message) = model.list(on: a) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("doesn't offer service connections"))
        let retry = Task { await model.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        await retry.value  // the catalog isn't loaded on a: no sources request
        #expect(model.list(on: a).value?.count == 4)
    }

    @Test func unverifiedSignInPagesAreNeverOpened() async {
        await loadAll(on: a)
        for page in ["https://evil.example/authorize?cb=x",
                     "https://api.zarz.moe/v2/challenge?cb=reef%3A%2F%2Fsession-grant%3Fcb_version%3Dv2grant",
                     Self.page().replacing("https://", with: "http://"),
                     Self.page().replacing("provider-oauth%2Ftd", with: "session-grant"),
                     Self.page().replacing("S256", with: "plain"),
                     Self.page().replacing("user.read+playback", with: "user.read"),
                     Self.page(Self.other), Self.page() + "#x", Self.page() + "&state=\(Self.state)"] {
            let task = await startConnect(on: a)
            #expect(transport.succeed(host: "a.test", path: "/api/connections/td/connect",
                                      body: Self.started(page: page)))
            await task.value
            #expect(model.messages[.td]?.contains("couldn't be checked") == true, "\(page)")
            #expect(model.pending == nil && model.phase(.td) == .idle)
        }
        #expect(web.opened.isEmpty)
    }

    // MARK: - The status check before any POST

    @Test func aServerThatLostItsMarkerGetsNoConnectPost() async {
        await loadAll(on: a)
        #expect(row(.td)?.canAuthorize == true)  // what the list said earlier is no permission to POST now
        let task = Task { await model.connect(.td, using: api(a), authenticator: web) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list(marked: false)))
        #expect(await transport.waitForRequests(1))  // what the status check found is shown: the rows, read again
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list(marked: false)))
        await task.value
        #expect(requests("POST", "/api/connections/td/connect").isEmpty && web.opened.isEmpty)
        #expect(model.messages[.td] == ConnectionRefusal.serverNeedsUpdate(.td).errorDescription)
        #expect(model.phase(.td) == .idle && model.busyKey == nil && model.pending == nil)
        #expect(row(.td)?.availability == .needsServerUpdate && row(.td)?.canAuthorize == false)
    }

    @Test func aProviderNeedingSetupGetsNoConnectPost() async {
        await loadAll(on: a)
        let task = Task { await model.connect(.qb, using: api(a), authenticator: web) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        await task.value
        #expect(requests("POST", "/api/connections/qb/connect").isEmpty && web.opened.isEmpty)
        #expect(model.messages[.qb] == ProviderSetup.text(for: .qb, reason: ""))
    }

    @Test func aCancelDuringTheStatusCheckSendsNoPost() async throws {
        await loadAll(on: a)
        let task = Task { await model.connect(.td, using: api(a), authenticator: web) }
        #expect(await transport.waitForRequests(1))
        model.cancel(.td)
        #expect(model.phase(.td) == .idle && model.busyKey == nil)
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        await task.value
        try await Task.sleep(for: .milliseconds(20))
        #expect(requests("POST", "/api/connections/td/connect").isEmpty && web.opened.isEmpty)
        #expect(requests("DELETE", "/api/connections/td/pending").isEmpty && transport.pendingCount == 0)
    }

    @Test func aServerChangeDuringTheStatusCheckSendsNoPost() async throws {
        await loadAll(on: a)
        let task = Task { await model.connect(.td, using: api(a), authenticator: web) }
        #expect(await transport.waitForRequests(1))
        switchServer(to: b)
        switchServer(to: a)  // A → B → A: the same address, a new generation
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        await task.value
        try await Task.sleep(for: .milliseconds(20))
        #expect(requests("POST", "/api/connections/td/connect").isEmpty && web.opened.isEmpty)
        #expect(model.phases.isEmpty && model.busyKey == nil && transport.pendingCount == 0)
    }

    // MARK: - TIDAL's error callback

    @Test func anErrorCallbackCancelsThatExactSignInAndCompletesNothing() async throws {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        web.finish(.callback(URL(string: Self.denied())!))
        #expect(await transport.waitForRequests(1))
        let cancel = try #require(requests("DELETE", "/api/connections/td/pending", on: a).first)
        #expect(body(cancel) == ["state": Self.state])
        #expect(model.pending == nil && model.awaitingKey == nil && model.phase(.td) == .cancelling)
        #expect(model.messages[.td] == SessionGrant.Denial.accessDenied.message(for: .td))
        #expect(model.messages[.td]?.contains("elsewhere") == false)  // never the provider's own text
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/pending",
                                  body: #"{"connection":\#(Self.row("td", "not_connected")),"cancelled":true}"#))
        #expect(await eventually { model.phase(.td) == .idle && model.busyKey == nil })
        #expect(requests("POST", "/api/connections/td/complete").isEmpty)
        #expect(row(.td)?.state == .notConnected)
    }

    @Test func aPastedErrorCallbackClearsTheFieldAndCancelsOnTheOriginalServer() async throws {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        model.manualCallback = Self.denied(error: "server_error")
        await model.submitManualCallback()
        #expect(model.manualCallback.isEmpty && model.manualMessage == nil)
        #expect(await transport.waitForRequests(1))
        #expect(requests("DELETE", "/api/connections/td/pending", on: a).count == 1)
        #expect(model.messages[.td] == SessionGrant.Denial.failed.message(for: .td))
        // The page's own late callback finds nothing pending.
        web.finish(.callback(URL(string: Self.callback())!))
        try await Task.sleep(for: .milliseconds(20))
        #expect(requests("POST", "/api/connections/td/complete").isEmpty)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/pending",
                                  body: #"{"connection":\#(Self.row("td", "not_connected")),"cancelled":true}"#))
        #expect(await eventually { model.phase(.td) == .idle })
    }

    // MARK: - Callback checks

    @Test func wrongCallbacksAreRefusedBeforeAnythingIsSent() async {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        let refused = [
            "reef://provider-oauth/td?state=\(Self.state)",  // no code
            "reef://session-grant?cb_version=v2grant&state=\(Self.state)&grant=g",  // the retired gateway's
            Self.callback(state: Self.other), Self.callback(code: "has space"),
            Self.callback() + "&code=second", Self.callback() + "&state=\(Self.state)",
            Self.callback() + "&session_secret=x", Self.callback() + "#frag",
            Self.callback().replacing("code=", with: "%63ode="),
            Self.callback().replacing("reef://provider-oauth/td", with: "reef://provider-oauth/td/x"),
            Self.callback().replacing("reef://provider-oauth/td", with: "reef://provider-oauth/qb"),
            Self.callback().replacing("reef://provider-oauth/td", with: "reef://user@provider-oauth/td"),
            Self.callback().replacing("reef://provider-oauth/td", with: "reef://provider-oauth:1/td"),
            Self.callback().replacing("reef://", with: "mornye://"),
            Self.callback().replacing("reef://", with: "https://"),
            Self.callback(code: String(repeating: "c", count: 2049)),
            Self.callback(code: "caf%C3%A9"), Self.callback(code: "%00"), Self.callback(code: "%ZZ"),
            Self.denied(state: Self.other),  // another sign-in's error doesn't cancel this one
        ]
        for text in refused {
            model.manualCallback = text
            await model.submitManualCallback()
            #expect(model.manualMessage != nil, "\(text)")
            #expect(model.manualCallback.isEmpty)  // the field is cleared even when refused
            #expect(model.pending?.state == Self.state, "a wrong callback doesn't burn the right one")
        }
        #expect(requests("POST", "/api/connections/td/complete").isEmpty)

        model.manualCallback = Self.callback()
        let submit = Task { await model.submitManualCallback() }
        #expect(await transport.waitForRequests(1))
        #expect(requests("POST", "/api/connections/td/complete").count == 1)
        #expect(model.manualCallback.isEmpty)
        // A second delivery of the very same callback finds nothing pending: no second POST.
        model.manualCallback = Self.callback()
        await model.submitManualCallback()
        #expect(model.manualMessage?.contains("No sign-in is waiting") == true)
        web.finish(.callback(URL(string: Self.callback())!))  // the page's own late copy
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/complete", body: Self.answer("connected")))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sources))
        await submit.value
        #expect(model.phase(.td) == .idle)
        #expect(requests("POST", "/api/connections/td/complete").count == 1)
        #expect(row(.td)?.state == .connected)
    }

    @Test func anExpiredVerificationIsDroppedWithoutSending() async {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        environment.now = environment.now.addingTimeInterval(ProviderConnections.pendingLimit)
        model.manualCallback = Self.callback()
        await model.submitManualCallback()
        #expect(model.pending == nil && model.phase(.td) == .idle)
        #expect(model.messages[.td]?.contains("expired") == true)
        #expect(requests("POST", "/api/connections/td/complete").isEmpty)
    }

    @Test func thePendingExpiryIsTheServersWhenSooner() async {
        await loadAll(on: a)
        let task = await startConnect(on: a)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/connect",
                                  body: Self.started(pendingExpires: "2026-10-22T12:35:56Z")))  // 60 s after `now`
        await task.value
        #expect(model.pending?.expiry == Date(timeIntervalSince1970: 1_792_672_556))
    }

    @Test func aPageThatCannotFinishKeepsTheVerificationForAPastedLink() async {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        web.finish(.failed)
        #expect(await eventually { model.manualMessage != nil })
        #expect(model.pending != nil && model.awaitingKey == .td)
        model.manualCallback = Self.callback()
        let submit = Task { await model.submitManualCallback() }
        #expect(await transport.waitForRequests(1))
        #expect(requests("POST", "/api/connections/td/complete", on: a).count == 1)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/complete", body: Self.answer("connected")))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sources))
        await submit.value
        #expect(row(.td)?.state == .connected)
    }

    // MARK: - Cancel

    @Test func cancelDropsTheVerificationAndCancelsThatStateOnTheOriginalServer() async throws {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        model.cancel(.td)
        #expect(model.pending == nil && model.phase(.td) == .cancelling && model.awaitingKey == nil)
        #expect(await transport.waitForRequests(1))
        let cancel = try #require(requests("DELETE", "/api/connections/td/pending", on: a).first)
        #expect(body(cancel) == ["state": Self.state])

        // Until that Cancel answers no Connect starts (the host could hand the same challenge back to it).
        await model.connect(.td, using: api(a), authenticator: web)
        await model.connect(.qb, using: api(a), authenticator: web)
        #expect(requests("POST", "/api/connections/td/connect").count == 1)
        #expect(requests("GET", "/api/connections").count == 2)  // the list and the first status check only

        // The page's late callback is ignored: nothing is pending any more.
        web.finish(.callback(URL(string: Self.callback())!))
        try await Task.sleep(for: .milliseconds(20))
        #expect(requests("POST", "/api/connections/td/complete").isEmpty)

        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/pending",
                                  body: #"{"connection":\#(Self.row("td", "not_connected")),"cancelled":true}"#))
        #expect(await eventually { model.phase(.td) == .idle && model.busyKey == nil })
        #expect(row(.td)?.state == .notConnected)

        // Now a new Connect may start, and gets its own challenge.
        _ = await startVerification(on: a, state: Self.newer)
        #expect(requests("POST", "/api/connections/td/connect").count == 2)
        #expect(model.pending?.state == Self.newer)
    }

    @Test func connectWaitsForACancelStillOnItsWay() async {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        model.cancel(.td)
        #expect(await transport.waitForRequests(1))
        // A server change and back (A → B → A) resets the screen, but the Cancel to A is still on its way.
        switchServer(to: b)
        switchServer(to: a)
        await loadAll(on: a)
        let connect = Task { await model.connect(.td, using: api(a), authenticator: web) }
        #expect(await eventually { model.phase(.td) == .starting })
        try? await Task.sleep(for: .milliseconds(20))
        #expect(requests("POST", "/api/connections/td/connect").count == 1)  // only the first Connect so far
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/pending",
                                  body: #"{"connection":\#(Self.row("td", "not_connected")),"cancelled":true}"#))
        #expect(await transport.waitForRequests(1))  // the status check, only after the Cancel landed
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        #expect(await transport.waitForRequests(1))
        #expect(requests("POST", "/api/connections/td/connect").count == 2)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/connect",
                                  body: Self.started(Self.newer)))
        await connect.value
        #expect(model.pending?.state == Self.newer)
    }

    @Test func cancelBeforeTheStartAnswersSendsNothingAndIgnoresItsAnswer() async throws {
        await loadAll(on: a)
        let task = await startConnect(on: a)
        model.cancel(.td)
        #expect(model.phase(.td) == .idle && model.busyKey == nil)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/connect", body: Self.started()))
        await task.value
        try await Task.sleep(for: .milliseconds(20))
        #expect(web.opened.isEmpty && model.pending == nil && model.phase(.td) == .idle)
        #expect(requests("DELETE", "/api/connections/td/pending").isEmpty)  // no cleanup of a reusable state
        #expect(transport.pendingCount == 0)
    }

    @Test func closingThePageIsACancel() async throws {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        web.finish(.cancelled)
        #expect(await transport.waitForRequests(1))
        #expect(body(try #require(requests("DELETE", "/api/connections/td/pending", on: a).first)) == ["state": Self.state])
        #expect(model.pending == nil)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/pending",
                                  body: #"{"connection":\#(Self.row("td", "not_connected")),"cancelled":true}"#))
        #expect(await eventually { model.phase(.td) == .idle })
    }

    // MARK: - Server changes

    @Test func aServerChangeDropsTheVerificationAndSendsNothingToTheNewServer() async throws {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        model.manualCallback = Self.callback()
        switchServer(to: b)
        #expect(model.pending == nil && model.manualCallback.isEmpty && model.phases.isEmpty)
        web.finish(.callback(URL(string: Self.callback())!))
        model.manualCallback = Self.callback()
        await model.submitManualCallback()
        try await Task.sleep(for: .milliseconds(20))
        #expect(transport.requests.allSatisfy { $0.url?.host() == "a.test" })  // nothing at all to b
        #expect(requests("POST", "/api/connections/td/complete").isEmpty)
        #expect(requests("DELETE", "/api/connections/td/pending").isEmpty)  // and no automatic cleanup
    }

    @Test func aToBToAIsANewGenerationForTheOldVerification() async throws {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        let old = model.generation
        switchServer(to: b)
        switchServer(to: a)
        #expect(model.generation == old + 2)
        web.finish(.callback(URL(string: Self.callback())!))
        try await Task.sleep(for: .milliseconds(20))
        #expect(requests("POST", "/api/connections/td/complete").isEmpty)
        #expect(model.list(on: a) == .loading && model.pending == nil)
    }

    @Test func aCompleteAnswerAfterABAIsNotApplied() async throws {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        web.finish(.callback(URL(string: Self.callback())!))
        #expect(await transport.waitForRequests(1))
        switchServer(to: b)
        switchServer(to: a)
        await loadAll(on: a)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/complete", body: Self.answer("connected")))
        try await Task.sleep(for: .milliseconds(30))
        #expect(row(.td)?.state == .notConnected)  // the reloaded list stands
        #expect(requests("GET", "/api/sources").count == 2)  // no refresh triggered by the stale answer
        #expect(model.phase(.td) == .idle && model.busyKey == nil)
    }

    @Test func aLateListFromBeforeABACannotReplaceTheCurrentOne() async {
        let first = Task { await model.load(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        switchServer(to: b)
        switchServer(to: a)
        let second = Task { await model.load(using: api(a)) }
        #expect(await transport.waitForRequests(2))
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list(td: "connected")))  // oldest
        await first.value
        #expect(model.list(on: a) == .loading)
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        await second.value
        #expect(row(.td)?.state == .notConnected)
    }

    @Test func aListForAnOldServerIsNeverAdopted() async {
        let load = Task { await model.load(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        switchServer(to: b)
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list(td: "connected")))
        await load.value
        #expect(model.list(on: a) == .loading && model.list(on: b) == .loading)
        await model.load(using: api(a))  // an old view's late task: refused, a is not the current server
        #expect(requests("GET", "/api/connections").count == 1)
    }

    // MARK: - Disconnect

    @Test func disconnectClearsOnTheCurrentServerAndRefreshesItsSources() async throws {
        await loadAll(on: a, list: Self.list(td: "connected"))
        let task = Task { await model.disconnect(.td, using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(model.phase(.td) == .disconnecting)
        #expect(try #require(requests("DELETE", "/api/connections/td", on: a).first).httpBody == nil)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td", body: Self.answer("not_connected")))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sources))
        await task.value
        #expect(row(.td)?.state == .notConnected && model.phase(.td) == .idle)
    }

    @Test func aDisconnectAnswerAfterAServerChangeIsDropped() async {
        await loadAll(on: a, list: Self.list(td: "connected"))
        let task = Task { await model.disconnect(.td, using: api(a)) }
        #expect(await transport.waitForRequests(1))
        switchServer(to: b)
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td", body: Self.answer("not_connected")))
        await task.value
        #expect(model.list(on: b) == .loading && model.phases.isEmpty)
        #expect(requests("GET", "/api/sources").count == 1)
        await model.disconnect(.td, using: api(a))  // a stale tap for the old server sends nothing
        #expect(requests("DELETE", "/api/connections/td").count == 1)
    }

    // MARK: - Errors

    @Test func typedErrorsAreActionableAndRetryable() async {
        await loadAll(on: a)
        let task = await startConnect(on: a)
        #expect(transport.respond(host: "a.test", path: "/api/connections/td/connect", status: 503, body: """
            {"error":"TIDAL is unavailable","code":"provider_unavailable","provider":"td","reason":"provider_unavailable",\
            "status":503,"retry_after":42,"retryable":true,"hint":"TIDAL is unavailable right now."}
            """))
        await task.value
        #expect(model.messages[.td] == "TIDAL is unavailable TIDAL is unavailable right now. Try again in 42 s.")
        #expect(model.phase(.td) == .idle && model.busyKey == nil && web.opened.isEmpty)
        // A retry is the owner's explicit tap.
        _ = await startVerification(on: a)
        #expect(requests("POST", "/api/connections/td/connect").count == 2)
    }

    @Test func aRefusedCompleteSaysWhatToDo() async {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        web.finish(.callback(URL(string: Self.callback())!))
        #expect(await transport.waitForRequests(1))
        #expect(transport.respond(host: "a.test", path: "/api/connections/td/complete", status: 409, body: """
            {"error":"That verification can't be used","code":"pending_state","provider":"td","reason":"expired",\
            "status":0,"retry_after":0,"retryable":false,"hint":"Choose Connect again."}
            """))
        #expect(await eventually { model.phase(.td) == .idle })
        #expect(model.messages[.td] == "That verification can't be used Choose Connect again.")
        #expect(model.pending == nil)
    }

    // MARK: - Another service's row

    static let unreadable = "The server's answer couldn't be read. Reef may need an update."

    @Test func aStartAnsweredForAnotherServiceOpensNothing() async {
        await loadAll(on: a)
        let task = await startConnect(on: a)
        let foreign = #"{"connection":\#(Self.row("am", "pending", pendingExpires: "2099-01-01T00:00:00Z")),"auth_url":"\#(Self.page())","state":"\#(Self.state)"}"#
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/connect", body: foreign))
        await task.value
        #expect(model.pending == nil && model.awaitingKey == nil && web.opened.isEmpty)
        #expect(model.phase(.td) == .idle && model.busyKey == nil && model.messages[.td] == Self.unreadable)
        #expect(row(.am)?.state == .connected && row(.td)?.state == .notConnected)
        // A callback for that state finds nothing to complete (and a regression can't hang the test on its POST).
        model.manualCallback = Self.callback()
        let submit = Task { await model.submitManualCallback() }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(requests("POST", "/api/connections/td/complete").isEmpty && requests("POST", "/api/connections/am/complete").isEmpty)
        _ = transport.fail(host: "a.test", path: "/api/connections/td/complete")
        await submit.value
        #expect(requests("GET", "/api/sources").count == 1)
    }

    @Test func aCompleteAnsweredForAnotherServiceChangesNoRow() async {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        web.finish(.callback(URL(string: Self.callback())!))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/complete",
                                  body: #"{"connection":\#(Self.row("am", "not_connected"))}"#))
        #expect(await eventually { model.phase(.td) == .idle })
        #expect(model.messages[.td] == Self.unreadable && model.pending == nil)
        #expect(row(.am)?.state == .connected && row(.td)?.state == .pending)  // the start's row stands
        try? await Task.sleep(for: .milliseconds(20))
        #expect(requests("GET", "/api/sources").count == 1 && transport.pendingCount == 0)
    }

    @Test func aDisconnectAnsweredForAnotherServiceChangesNoRow() async {
        await loadAll(on: a, list: Self.list(td: "connected"))
        let task = Task { await model.disconnect(.td, using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td",
                                  body: #"{"connection":\#(Self.row("am", "not_connected"))}"#))
        await task.value
        #expect(model.phase(.td) == .idle && model.messages[.td] == Self.unreadable)
        #expect(row(.am)?.state == .connected && row(.td)?.state == .connected)
        #expect(requests("GET", "/api/sources").count == 1 && transport.pendingCount == 0)
    }

    @Test func aCancelAnsweredForAnotherServiceChangesNoRow() async {
        await loadAll(on: a)
        _ = await startVerification(on: a)
        model.cancel(.td)
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/pending",
                                  body: #"{"connection":\#(Self.row("am", "not_connected")),"cancelled":true}"#))
        #expect(await eventually { model.phase(.td) == .idle && model.busyKey == nil })
        #expect(row(.am)?.state == .connected && row(.td)?.state == .pending)  // the start's row stands
        #expect(requests("GET", "/api/sources").count == 1)
    }

    // MARK: - Playback policy after a change

    @Test func aCompleteADisconnectAndRefreshAskForTheSameServersPolicy() async {
        let calls = PolicyCalls()
        model.sourcesChanged = { api in calls.servers.append(api.server) }
        await loadAll(on: a)
        _ = await startVerification(on: a)
        web.finish(.callback(URL(string: Self.callback())!))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/complete", body: Self.answer("connected")))
        #expect(await transport.waitForRequests(1))
        #expect(calls.servers.isEmpty)  // only once the source list answered
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sourcesWithTidal))
        #expect(await eventually { calls.servers == [a] })

        let disconnect = Task { await model.disconnect(.td, using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td", body: Self.answer("not_connected")))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sources))
        await disconnect.value
        #expect(calls.servers == [a, a])

        let refresh = Task { await model.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list()))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sources))
        await refresh.value
        #expect(calls.servers == [a, a, a])
    }

    @Test func aCompleteParkedInTheSourceRefreshThenABAAsksForNoPolicy() async {
        let calls = PolicyCalls()
        model.sourcesChanged = { api in calls.servers.append(api.server) }
        await loadAll(on: a)
        _ = await startVerification(on: a)
        web.finish(.callback(URL(string: Self.callback())!))
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections/td/complete", body: Self.answer("connected")))
        #expect(await transport.waitForRequests(1))  // the source refresh, parked
        switchServer(to: b)
        switchServer(to: a)
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sourcesWithTidal))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(calls.servers.isEmpty)
        #expect(catalog.sources(on: a) == .loading)
    }

    @Test func aRefreshParkedInTheSourceRefreshThenABAAsksForNoPolicy() async {
        let calls = PolicyCalls()
        model.sourcesChanged = { api in calls.servers.append(api.server) }
        await loadAll(on: a)
        let refresh = Task { await model.refresh(using: api(a)) }
        #expect(await transport.waitForRequests(1))
        #expect(transport.succeed(host: "a.test", path: "/api/connections", body: Self.list(td: "connected")))
        #expect(await transport.waitForRequests(1))  // the source refresh, parked
        switchServer(to: b)
        switchServer(to: a)
        #expect(transport.succeed(host: "a.test", path: "/api/sources", body: Self.sourcesWithTidal))
        await refresh.value
        #expect(calls.servers.isEmpty)
    }
}

/// The servers `ProviderConnections.sourcesChanged` was called for.
@MainActor
private final class PolicyCalls {
    var servers: [ServerAddress] = []
}
