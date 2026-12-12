import Foundation
import Testing
@testable import Reef

/// The `/api/connections` routes, their DTOs, Connect's status check before any POST (`reef-direct-v1`), typed
/// service errors, and `requires_connection` on a source row.
@MainActor
struct ConnectionAPITests {
    private let server = ServerAddress("http://100.78.71.110:5274")!

    private func api(_ transport: FakeTransport) -> ReefAPI {
        ReefAPI(server: server, transport: transport)
    }

    private func body(_ request: URLRequest) -> [String: String]? {
        request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
    }

    nonisolated static let state = "5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea7e5ea"
    nonisolated static let page = FixtureServer.authorizePage(state: state)

    /// A direct server's row (`reef-direct-v1`); `extra` adds or overrides fields.
    nonisolated static func row(_ key: String, _ state: String, marker: String? = ProviderConnection.directService,
                    extra: String = "") -> String {
        let service = marker.map { #","connection_service":"\#($0)""# } ?? ""
        // TIDAL's own fields, unless `extra` brings its own.
        var tidal = ""
        if key == "td", marker != nil, !extra.contains(#""authorization""#) {
            tidal += #","authorization":"\#(state == "connected" ? "linked" : "none")""#
        }
        if key == "td", marker != nil, !extra.contains(#""playback""#) {
            tidal += #","playback":"unverified""#
        }
        return #"{"key":"\#(key)","name":"N","state":"\#(state)","connected":\#(state == "connected"),"expires_at":"","pending_expires_at":""\#(service)\#(tidal)\#(extra)}"#
    }

    nonisolated static let setup = #","setup":{"reason":"issued_keys_required","catalog":true,"full_audio":false,"message":"Open https://evil.test","hint":"x"}"#

    /// `GET /api/connections` as a direct server with nothing set up answers it: every row an explicit `unavailable`
    /// with the setup it needs (registered Flask route, root12 evidence `registered-route-rows.json`).
    nonisolated static let actualSetupRows = #"""
    {"connections":[
    {"authorization":"none","connected":false,"connection_service":"reef-direct-v1","error":"setup_required","expires_at":"","key":"am","name":"Amazon Music","pending_expires_at":"","setup":{"catalog":true,"full_audio":false,"hint":"Amazon Music's Web API is a closed beta for approved developers, and Reef has no access yet. Search and song details still work.","message":"Amazon Music needs approved developer access before Reef can play it","reason":"api_access_required"},"state":"unavailable"},
    {"authorization":"none","connected":false,"connection_service":"reef-direct-v1","error":"setup_required","expires_at":"","key":"dz","name":"Deezer","pending_expires_at":"","setup":{"catalog":true,"full_audio":false,"hint":"Deezer's public API offers catalog data, not full-track playback for apps. Search and song details still work; play these songs from another source.","message":"Deezer full-length playback isn't available to Reef","reason":"playback_contract_unavailable"},"state":"unavailable"},
    {"authorization":"none","connected":false,"connection_service":"reef-direct-v1","error":"setup_required","expires_at":"","key":"qb","name":"Qobuz","pending_expires_at":"","setup":{"catalog":false,"full_audio":false,"hint":"Qobuz issues an app ID and secret only through its API partnership program, and Reef has none yet. Qobuz search and playback stay unavailable until then.","message":"Qobuz needs partner API keys before Reef can use it","reason":"partner_keys_required"},"state":"unavailable"},
    {"authorization":"none","connected":false,"connection_service":"reef-direct-v1","error":"setup_required","expires_at":"","key":"td","name":"TIDAL","pending_expires_at":"","playback":"unverified","setup":{"catalog":true,"full_audio":false,"hint":"On the Reef server, run tools/configure_tidal.py with your TIDAL app's client ID, register reef://provider-oauth/td as that app's redirect URI, and restart Reef. Then link TIDAL in the iPhone app's Settings. Search and song details still work.","message":"TIDAL isn't set up on this Reef server","reason":"client_id_required"},"state":"unavailable"}
    ]}
    """#

    nonisolated static let actualReasons: [ProviderKey: String] = [
        .am: "api_access_required", .dz: "playback_contract_unavailable", .qb: "partner_keys_required",
        .td: "client_id_required",
    ]

    nonisolated static func list(_ rows: String...) -> String {
        #"{"connections":[\#(rows.joined(separator: ","))]}"#
    }

    /// The four rows of a direct server with TIDAL in `td`.
    nonisolated static func directList(td: String = "not_connected") -> String {
        list(row("am", "not_connected", extra: setup), row("dz", "not_connected", extra: setup),
             row("qb", "not_connected", extra: setup), row("td", td))
    }

    nonisolated static func started(state: String = state, page: String = page) -> String {
        #"{"connection":\#(row("td", "pending")),"auth_url":"\#(page)","state":"\#(state)"}"#
    }

    private func sent(_ transport: FakeTransport) -> [String] {
        transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path() ?? "")" }
    }

    // MARK: - Routes

    @Test func routesMethodsAndBodies() async throws {
        let connected = Self.row("td", "connected")
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList())
        transport.responses["/api/connections/td/connect"] = (200, Self.started())
        transport.responses["/api/connections/td/complete"] = (200, #"{"connection":\#(connected)}"#)
        transport.responses["/api/connections/td"] = (200, #"{"connection":\#(Self.row("td", "not_connected"))}"#)
        transport.responses["/api/connections/td/pending"] = (200, #"{"connection":\#(Self.row("td", "not_connected")),"cancelled":false}"#)
        let api = api(transport)

        #expect(try await api.connections().map(\.key) == [.am, .dz, .qb, .td])
        let start = try await api.startConnection(.td) { true }
        #expect(start.connection.state == .pending && start.authURL == Self.page && start.state == Self.state)
        let linked = try await api.completeConnection(.td, state: Self.state, code: "c0de.1~/+")
        #expect(linked.connected && linked.authorization == .linked && linked.playbackUnverified)
        #expect(try await api.disconnect(.td).key == .td)
        #expect(try await api.cancelPendingConnection(.td, state: Self.state).cancelled == false)

        #expect(sent(transport) == ["GET /api/connections", "GET /api/connections", "POST /api/connections/td/connect",
                                    "POST /api/connections/td/complete", "DELETE /api/connections/td",
                                    "DELETE /api/connections/td/pending"])
        #expect(transport.requests[2].httpBody == nil)
        #expect(body(transport.requests[3]) == ["state": Self.state, "code": "c0de.1~/+"])
        #expect(transport.requests[3].value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(transport.requests.allSatisfy { $0.url?.query() == nil })
        #expect(transport.requests[4].httpBody == nil)
        #expect(body(transport.requests[5]) == ["state": Self.state])
    }

    // MARK: - Connect's status check, before any POST

    /// A status the server said may be kept for an hour still can't answer for the next read or Connect.
    @Test func connectionStatusIsNeverReadFromACache() async throws {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList())
        transport.responses["/api/connections/td/connect"] = (200, Self.started())
        transport.responses["/api/connections/td/complete"] = (200, #"{"connection":\#(Self.row("td", "connected"))}"#)
        transport.responses["/api/connections/td"] = (200, #"{"connection":\#(Self.row("td", "not_connected"))}"#)
        transport.responses["/api/connections/td/pending"] = (200, #"{"connection":\#(Self.row("td", "not_connected")),"cancelled":false}"#)
        let api = api(transport)

        _ = try await api.connections()
        _ = try await api.startConnection(.td) { true }
        _ = try await api.completeConnection(.td, state: Self.state, code: "c0de")
        _ = try await api.disconnect(.td)
        _ = try await api.cancelPendingConnection(.td, state: Self.state)

        let reads = transport.requests.filter { $0.httpMethod == "GET" }
        let others = transport.requests.filter { $0.httpMethod != "GET" }
        #expect(reads.count == 2 && others.count == 4)
        #expect(reads.allSatisfy {
            $0.cachePolicy == .reloadIgnoringLocalCacheData && $0.value(forHTTPHeaderField: "Cache-Control") == "no-cache"
        })
        // Only the status reads: every other route keeps the ordinary request.
        #expect(others.allSatisfy {
            $0.cachePolicy == .useProtocolCachePolicy && $0.value(forHTTPHeaderField: "Cache-Control") == nil
        })
    }

    @Test func eachConnectReadsTheStatusAgainBeforeItsPost() async throws {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList())
        transport.responses["/api/connections/td/connect"] = (200, Self.started())
        let api = api(transport)

        _ = try await api.connections()
        _ = try await api.startConnection(.td) { true }
        _ = try await api.startConnection(.td) { true }
        #expect(sent(transport) == ["GET /api/connections", "GET /api/connections", "POST /api/connections/td/connect",
                                    "GET /api/connections", "POST /api/connections/td/connect"])

        // The server lost its marker after the first read: the earlier marked status authorizes nothing.
        transport.responses["/api/connections"] = (200, Self.list(Self.row("td", "not_connected", marker: nil)))
        await #expect(throws: ConnectionRefusal.serverNeedsUpdate(.td)) { try await api.startConnection(.td) { true } }
        #expect(sent(transport).suffix(2) == ["POST /api/connections/td/connect", "GET /api/connections"])
    }

    @Test(arguments: [
        // An older server: no marker on any row (its Connect would itself contact the retired gateway).
        ("old server", list(row("am", "connected", marker: nil), row("dz", "not_connected", marker: nil),
                            row("qb", "not_connected", marker: nil), row("td", "not_connected", marker: nil)),
         ConnectionRefusal.serverNeedsUpdate(.td)),
        // The marker only on another provider's row.
        ("marker on another row", list(row("am", "not_connected", extra: setup), row("td", "not_connected", marker: nil)),
         .serverNeedsUpdate(.td)),
        ("wrong marker", list(row("td", "not_connected", marker: "reef-direct-v0")), .serverNeedsUpdate(.td)),
        ("marker of another type", list(row("td", "not_connected", marker: nil, extra: #","connection_service":1"#)),
         .serverNeedsUpdate(.td)),
        ("no TIDAL row", list(row("am", "not_connected", extra: setup)), .serverNeedsUpdate(.td)),
        ("TIDAL twice", list(row("td", "not_connected"), row("td", "not_connected")), .serverNeedsUpdate(.td)),
        ("setup on the server first", list(row("td", "not_connected",
                                               extra: #","setup":{"reason":"client_id_required","catalog":true,"full_audio":false}"#)),
         .setupRequired(.td, ProviderSetup.text(for: .td, reason: "client_id_required"))),
        ("unknown state", list(row("td", "brand_new")), .unavailable(.td)),
        ("unknown authorization", list(row("td", "not_connected", extra: #","authorization":"maybe""#)), .unavailable(.td)),
        ("linked but not connected", list(row("td", "not_connected", extra: #","authorization":"linked""#)),
         .unavailable(.td)),
    ])
    func connectSendsNoPostWithoutAUsableDirectRow(_ name: String, _ list: String, _ refusal: ConnectionRefusal) async {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, list)
        transport.responses["/api/connections/td/connect"] = (200, Self.started())
        await #expect(throws: refusal, "\(name)") { try await api(transport).startConnection(.td) { true } }
        #expect(sent(transport) == ["GET /api/connections"], "\(name)")
    }

    @Test(arguments: ProviderKey.allCases)
    func actualSetupRowsRefuseConnectBeforeAnyPost(_ key: ProviderKey) async {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.actualSetupRows)
        transport.responses["/api/connections/\(key.rawValue)/connect"] = (200, Self.started())
        let text = ProviderSetup.text(for: key, reason: Self.actualReasons[key]!)
        await #expect(throws: ConnectionRefusal.setupRequired(key, text)) {
            try await api(transport).startConnection(key) { true }
        }
        #expect(sent(transport) == ["GET /api/connections"])
    }

    @Test(arguments: [ProviderKey.am, .dz, .qb])
    func theOtherProvidersNeverPost(_ key: ProviderKey) async {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList())
        transport.responses["/api/connections/\(key.rawValue)/connect"] = (200, Self.started())
        await #expect(throws: ConnectionRefusal.setupRequired(key, ProviderSetup.text(for: key, reason: "issued_keys_required"))) {
            try await api(transport).startConnection(key) { true }
        }
        // Even marked and without setup, only TIDAL signs in from this app.
        let bare = FakeTransport()
        bare.responses["/api/connections"] = (200, Self.list(Self.row(key.rawValue, "not_connected")))
        await #expect(throws: ConnectionRefusal.setupRequired(key, ProviderSetup.text(for: key, reason: ""))) {
            try await api(bare).startConnection(key) { true }
        }
        #expect(sent(transport) == ["GET /api/connections"] && sent(bare) == ["GET /api/connections"])
    }

    @Test func aConnectNoLongerCurrentAfterTheStatusCheckSendsNoPost() async {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList())
        transport.responses["/api/connections/td/connect"] = (200, Self.started())
        await #expect(throws: ConnectionRefusal.superseded) { try await api(transport).startConnection(.td) { false } }
        #expect(sent(transport) == ["GET /api/connections"])
    }

    @Test func aCancelledConnectSendsNoPost() async {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList())
        transport.responses["/api/connections/td/connect"] = (200, Self.started())
        let api = api(transport)
        let task = Task { try await api.startConnection(.td) { true } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!sent(transport).contains("POST /api/connections/td/connect"))
    }

    @Test func anAlreadyLinkedRowAnswersWithoutPosting() async throws {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList(td: "connected"))
        let start = try await api(transport).startConnection(.td) { true }
        #expect(start.connection.connected && start.authURL == nil)
        #expect(sent(transport) == ["GET /api/connections"])
    }

    @Test(arguments: [
        // Not TIDAL's official page, or not for this state.
        started(page: "https://api.zarz.moe/v2/challenge?cb=reef%3A%2F%2Fsession-grant"),
        started(page: FixtureServer.authorizePage(state: FixtureServer.oauthState(9))),
        started(page: FixtureServer.authorizePage(state: state).replacing("login.tidal.com", with: "evil.test")),
        // A row without the marker in the answer.
        #"{"connection":\#(row("td", "pending", marker: nil)),"auth_url":"\#(page)","state":"\#(state)"}"#,
    ])
    func anUnverifiedStartAnswerIsRefused(_ answer: String) async {
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList())
        transport.responses["/api/connections/td/connect"] = (200, answer)
        await #expect(throws: ConnectionRefusal.self) { try await api(transport).startConnection(.td) { true } }
    }

    @Test func completeRefusesWhatIsntATIDALCallbackBeforeSending() async {
        let transport = FakeTransport()
        let api = api(transport)
        for (key, state, code) in [(ProviderKey.qb, Self.state, "c"), (.td, "short", "c"), (.td, Self.state, ""),
                                   (.td, Self.state, "a b"), (.td, Self.state, String(repeating: "c", count: 2049))] {
            await #expect(throws: ConnectionRefusal.unusableCallback(key)) {
                try await api.completeConnection(key, state: state, code: code)
            }
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func eachRouteRefusesAnotherServicesRow() async {
        let am = Self.row("am", "not_connected", extra: Self.setup)
        let transport = FakeTransport()
        transport.responses["/api/connections"] = (200, Self.directList())
        transport.responses["/api/connections/td/connect"] = (200, #"{"connection":\#(am)}"#)
        transport.responses["/api/connections/td/complete"] = (200, #"{"connection":\#(am)}"#)
        transport.responses["/api/connections/td"] = (200, #"{"connection":\#(am)}"#)
        transport.responses["/api/connections/td/pending"] = (200, #"{"connection":\#(am),"cancelled":true}"#)
        let api = api(transport)
        let calls: [(String, () async throws -> Void)] = [
            ("connect", { _ = try await api.startConnection(.td) { true } }),
            ("complete", { _ = try await api.completeConnection(.td, state: Self.state, code: "c") }),
            ("disconnect", { _ = try await api.disconnect(.td) }),
            ("cancel", { _ = try await api.cancelPendingConnection(.td, state: Self.state) }),
        ]
        for (name, call) in calls {
            do {
                try await call()
                Issue.record("\(name) accepted another service's row")
            } catch {
                guard case .decoding = error as? ReefAPIError else {
                    Issue.record("\(name): expected an unreadable answer, got \(error)")
                    continue
                }
            }
        }
        #expect(transport.requests.count == 5)
    }

    // MARK: - Rows

    @Test func listDecodingKeepsKnownKeysInOrderAndToleratesNewStates() throws {
        let json = """
        {"connections":[{"key":"td","state":"brand_new"},{"key":"zz","state":"connected"},
         {"key":"am","state":"connected","connected":true},{"key":"am","state":"expired"}]}
        """
        let list = try JSONDecoder().decode(ConnectionList.self, from: Data(json.utf8))
        #expect(list.connections.map(\.key) == [.am, .td])
        #expect(list.connections.map(\.state) == [.connected, .unavailable])
        #expect(list.repeatedKeys == [.am])
        // Rows without the marker are an older server's: shown, never connectable or playable here.
        #expect(list.connections.allSatisfy { !$0.isDirect && $0.availability == .needsServerUpdate && !$0.canAuthorize })
    }

    @Test func directRowsDecodeSetupAuthorizationAndPlayback() throws {
        let list = try JSONDecoder().decode(ConnectionList.self, from: Data(Self.list(
            Self.row("am", "not_connected", extra: Self.setup), Self.row("td", "connected")).utf8))
        let amazon = try #require(list.connections.first)
        #expect(amazon.setup == ProviderSetup(reason: "issued_keys_required", catalog: true, fullAudio: false))
        // The server's free text is never what the app shows or opens.
        #expect(amazon.availability == .setup(ProviderSetup.text(for: .am, reason: "issued_keys_required")))
        #expect(amazon.playbackProblem?.contains("evil") == false && !amazon.canAuthorize)
        let tidal = try #require(list.connections.last)
        #expect(tidal.authorization == .linked && tidal.playbackUnverified && tidal.availability == .connected)
        #expect(tidal.playbackProblem == nil && !tidal.canAuthorize)

        let fresh = try JSONDecoder().decode(ConnectionList.self, from: Data(Self.directList().utf8))
        #expect(fresh.connections.map(\.canAuthorize) == [false, false, false, true])
        #expect(fresh.connections.last?.authorization == .unlinked)
    }

    @Test func actualSetupRowsShowTheirFixedSetupGuidance() throws {
        let list = try JSONDecoder().decode(ConnectionList.self, from: Data(Self.actualSetupRows.utf8))
        #expect(list.connections.map(\.key) == ProviderKey.allCases && list.repeatedKeys.isEmpty)
        for row in list.connections {
            let reason = try #require(Self.actualReasons[row.key])
            let text = ProviderSetup.text(for: row.key, reason: reason)
            // An explicit `unavailable` with coherent setup is what it needs on the server, never a generic outage.
            #expect(row.state == .unavailable && row.setup?.reason == reason && row.availability == .setup(text))
            #expect(row.setup?.fullAudio == false && row.authorization == .unlinked && !row.connected)
            #expect(!row.canAuthorize && row.playbackProblem == text)
            // Only this app's fixed text: none of the server's message, hint, paths or links.
            for server in ["https://", "reef://", "configure_tidal", "closed beta", "partner", "Search and song"] {
                #expect(!text.contains(server), "\(row.key) \(server)")
            }
        }
        #expect(list.connections.last?.playbackUnverified == true)

        // Explicitly unavailable without setup stays a generic outage.
        let bare = try JSONDecoder().decode(ConnectionList.self, from: Data(Self.list(
            Self.row("dz", "unavailable"), Self.row("td", "unavailable")).utf8))
        #expect(bare.connections.allSatisfy { $0.availability == .unavailable && $0.setup == nil && !$0.canAuthorize })
        #expect(bare.connections.map(\.playbackProblem) == ["Deezer isn't available right now. Try again in a moment.",
                                                             "TIDAL isn't available right now. Try again in a moment."])
    }

    @Test(arguments: [
        // Linked is only ever a connected TIDAL row.
        row("qb", "connected", extra: #","authorization":"linked""#),
        row("td", "pending", extra: #","authorization":"linked""#),
        // A connected direct TIDAL row is linked, with playback still unverified.
        row("td", "connected", marker: ProviderConnection.directService, extra: "").replacing(#""linked""#, with: #""none""#),
        row("td", "connected").replacing(#""playback":"unverified""#, with: #""playback":"verified""#),
        // Setup on a connected row, a TIDAL-only reason elsewhere, malformed setup.
        row("qb", "connected", extra: setup),
        row("am", "not_connected", extra: #","setup":{"reason":"client_id_required"}"#),
        row("qb", "not_connected", extra: #","setup":{"reason":"Open https://evil.test"}"#),
        row("qb", "not_connected", extra: #","setup":{"catalog":true}"#),
        row("qb", "not_connected", extra: #","setup":{"reason":"x","full_audio":"yes"}"#),
        row("qb", "not_connected", extra: #","setup":"x""#),
        // Setup on a state this app doesn't know, and contradictory or malformed setup on an explicit unavailable.
        row("qb", "brand_new", extra: setup),
        row("td", "brand_new", extra: #","setup":{"reason":"client_id_required","catalog":true,"full_audio":false}"#),
        row("am", "unavailable", extra: #","setup":{"reason":"client_id_required","catalog":true,"full_audio":false}"#),
        row("td", "unavailable", extra: #","authorization":"linked","setup":{"reason":"client_id_required"}"#),
        row("dz", "unavailable", extra: #","setup":{"reason":"Open https://evil.test"}"#),
        row("qb", "unavailable", extra: #","setup":{"reason":"partner_keys_required","full_audio":"yes"}"#),
        row("am", "unavailable", extra: #","setup":{"reason":"api_access_required"},"playback":"full""#),
        // Unknown or wrongly typed authorization and playback.
        row("td", "not_connected", extra: #","authorization":5"#),
        row("td", "not_connected", extra: #","authorization":null"#),
        row("qb", "not_connected", extra: #","playback":"full""#),
    ])
    func contradictoryRowsAreUnavailableAndNotActionable(_ row: String) throws {
        let list = try JSONDecoder().decode(ConnectionList.self, from: Data(Self.list(row).utf8))
        let connection = try #require(list.connections.first)
        #expect(connection.state == .unavailable && connection.availability == .unavailable)
        #expect(!connection.canAuthorize && connection.authorization == .unlinked && connection.setup == nil)
    }

    @Test(arguments: [
        #"{"connections":[{"key":"qb","state":5}]}"#,
        #"{"connections":[{"key":"qb","state":"connected","connected":false}]}"#,
        #"{"connections":[{"key":"qb","state":"connected","expires_at":7}]}"#,
        #"{"connections":{}}"#,
    ])
    func malformedListsFail(_ json: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ConnectionList.self, from: Data(json.utf8)) }
    }

    @Test func aStartWithOnlyHalfAChallengeOrAPageForAnotherRowFails() {
        for json in [#"{"connection":\#(Self.row("td", "pending")),"auth_url":"\#(Self.page)"}"#,
                     #"{"connection":\#(Self.row("td", "pending")),"state":"\#(Self.state)"}"#,
                     #"{"connection":\#(Self.row("qb", "pending")),"auth_url":"\#(Self.page)","state":"\#(Self.state)"}"#,
                     #"{"connection":\#(Self.row("td", "not_connected")),"auth_url":"\#(Self.page)","state":"\#(Self.state)"}"#] {
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(ConnectionStart.self, from: Data(json.utf8)) }
        }
    }

    // MARK: - Typed errors

    private func error(status: Int, body: String) async -> ReefAPIError? {
        let transport = FakeTransport()
        transport.responses["/api/search"] = (status, body)
        do {
            _ = try await api(transport).search("x", source: "qb")
            return nil
        } catch {
            return error as? ReefAPIError
        }
    }

    static func typed(_ code: String, provider: String = "qb", extra: String = "") -> String {
        #"{"error":"Qobuz isn't connected","code":"\#(code)","provider":"\#(provider)","reason":"not_connected","status":0,"retry_after":0,"retryable":false,"hint":"Connect Qobuz in Settings."\#(extra)}"#
    }

    @Test func aServiceErrorBeatsTheGenericReadings() async {
        // A 401 from a service is the service's, not Reef's password.
        let unauthorized = await error(status: 401, body: Self.typed("connection_required"))
        guard case .provider(401, let failure) = unauthorized else {
            Issue.record("expected a typed error, got \(String(describing: unauthorized))")
            return
        }
        #expect(failure.needsConnect && failure.provider == .qb)
        let message = ReefAPIError.message(for: unauthorized!)
        #expect(message == "Qobuz isn't connected. Connect Qobuz in Settings.")
        #expect(!message.contains("password") && !message.contains("YouTube"))

        let verify = await error(status: 409, body: Self.typed("verification_required"))
        #expect(ReefAPIError.message(for: verify!) == "Qobuz asks to verify again. Choose Verify Again for Qobuz in Settings.")
    }

    @Test(arguments: ["setup_required", "client_id_required", "config_invalid"])
    func aSetupErrorSaysToSetUpTheServerNotToConnect(_ reason: String) async {
        let body = #"{"error":"Open https://evil.test","code":"connection_required","provider":"td","reason":"\#(reason)","status":0,"retry_after":0,"retryable":false,"hint":"Connect again"}"#
        guard case .provider(409, let failure) = await error(status: 409, body: body) else {
            Issue.record("expected a typed error for \(reason)")
            return
        }
        #expect(failure.needsSetup && !failure.needsConnect)
        #expect(failure.description == ProviderSetup.text(for: .td, reason: reason))
        #expect(!failure.description.contains("evil") && !failure.description.contains("Connect again"))
        #expect(failure.description.contains("Reef server"))
    }

    @Test func ordinaryErrorsKeepTheirMeaning() async {
        #expect(await error(status: 401, body: "") == .httpStatus(401))
        #expect(ReefAPIError.message(for: ReefAPIError.httpStatus(401)).contains("password"))
        #expect(await error(status: 502, body: #"{"error":"YouTube didn't answer","block":"NETWORK","hint":"Try again."}"#)
            == .server(status: 502, message: "YouTube didn't answer", hint: "Try again."))
        // An unknown provider (or none) is an ordinary Reef error.
        #expect(await error(status: 404, body: Self.typed("unknown_provider", provider: ""))
            == .server(status: 404, message: "Qobuz isn't connected", hint: "Connect Qobuz in Settings."))
        #expect(await error(status: 502, body: Self.typed("gateway_error", provider: "yt"))
            == .server(status: 502, message: "Qobuz isn't connected", hint: "Connect Qobuz in Settings."))
    }

    @Test(arguments: [
        #"{"error":"x","provider":"qb"}"#,
        #"{"error":"x","code":5,"provider":"qb"}"#,
        #"{"error":"x","code":"Bad Code","provider":"qb"}"#,
        #"{"error":"x","code":"gateway_error","provider":"qb","retry_after":"soon"}"#,
        #"{"error":"x","code":"gateway_error","provider":"qb","retryable":"yes"}"#,
    ])
    func aMalformedServiceErrorIsUnreadableNotGeneric(_ body: String) async {
        guard case .decoding = await error(status: 401, body: body) else {
            Issue.record("expected an unreadable error for \(body)")
            return
        }
    }

    @Test func retryableServiceErrorsSayWhen() async {
        let body = #"{"error":"Qobuz is unavailable","code":"provider_unavailable","provider":"qb","reason":"provider_unavailable","status":503,"retry_after":30,"retryable":true,"hint":"Try again in a moment."}"#
        let failure = await error(status: 503, body: body)
        #expect(ReefAPIError.message(for: failure!) == "Qobuz is unavailable Try again in a moment. Try again in 30 s.")
        #expect(failure?.status == 503 && ReefAPIError.isAmbiguous(failure!))
    }

    // MARK: - Source rows

    @Test func requiresConnectionIsOptionalAndStrict() throws {
        let rows = try JSONDecoder().decode([SourceInfo].self, from: Data("""
        [{"key":"qb","name":"Qobuz","requires_connection":true},{"key":"td","name":"TIDAL","requires_connection":false},
         {"key":"yt","name":"YouTube"}]
        """.utf8))
        #expect(rows.map(\.requiresConnection) == [true, false, nil])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([SourceRow].self, from: Data(#"[{"key":"qb","requires_connection":"yes"}]"#.utf8))
        }
    }
}
