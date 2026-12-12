import Foundation
import Testing
@testable import Reef

/// The player and the provider services (`am`, `dz`, `qb`, `td`): a stream id of one of them loads only after the
/// server's connection rows (`GET /api/connections`, marked `reef-direct-v1`) say it is connected, a library copy is
/// never gated, and a final stream failure asks once more to say what to do. Answers that land after a newer selection, a command or a
/// server change (A → B → A too) change nothing.
@MainActor
struct PlaybackConnectionBridgeTests {
    private let gate = GatedTransport()
    private let h: PlaybackHarness

    private static let qobuz = Track(id: "qb:101", title: "Q", artist: "Q", duration: 100)
    private static let keptQobuz = Track(id: "qb:102", title: "Kept Q", artist: "Q", duration: 100, libraryID: "lib102")
    private static let youTube = Track(id: "aaaaaaaaaa1", title: "Y", artist: "Y", duration: 100)
    private static let host = "reef.test"
    private static let allSources: Set<String> = ["yt", "mc", "nd", "js", "sc", "am", "dz", "qb", "td"]

    init() {
        h = PlaybackHarness(transport: gate)
    }

    // MARK: - Fixtures

    /// A direct server's row (`reef-direct-v1`), unless `marked` is false (an older server's, still on the gateway).
    private static func row(_ key: String, _ state: String, marked: Bool = true) -> String {
        var fields = ""
        if marked {
            fields += #","connection_service":"reef-direct-v1""#
            if key == "td" {
                fields += #","authorization":"\#(state == "connected" ? "linked" : "none")","playback":"unverified""#
            }
        }
        return #"{"key":"\#(key)","name":"N","state":"\#(state)","connected":\#(state == "connected"),"expires_at":"","pending_expires_at":""\#(fields)}"#
    }

    private static func list(qb: String, marked: Bool = true) -> String {
        #"{"connections":[\#(row("am", "connected", marked: marked)),\#(row("dz", "not_connected", marked: marked)),\#(row("qb", qb, marked: marked)),\#(row("td", "connected", marked: marked))]}"#
    }

    /// What Qobuz needs before it plays from a direct server: provider access set up on the server.
    private static let qobuzSetup = ProviderSetup.text(for: .qb, reason: "")

    private func path(_ url: URL?) -> String? {
        url?.path(percentEncoded: true)
    }

    private var statusChecks: [URLRequest] {
        gate.requests.filter { $0.url?.path() == "/api/connections" }
    }

    private func useAllSources(preferLibrary: Bool = true) {
        h.controller.updatePolicy(TestPolicies.policy(sources: Self.allSources, preferLibrary: preferLibrary),
                                  for: PlaybackHarness.server)
    }

    /// Answers the oldest waiting connection check.
    private func answerCheck(qb: String) async -> Bool {
        guard await gate.waitForRequests(1) else { return false }
        return gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: qb))
    }

    /// Plays Qobuz with the connection check answered "connected", up to playing.
    private func startConnectedQobuz(on controller: PlaybackController? = nil) async {
        let controller = controller ?? h.controller
        controller.play([Self.qobuz], startingAt: 0)
        #expect(await answerCheck(qb: "connected"))
        #expect(await eventually { h.engine.loads.count == 1 })
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)
        #expect(controller.status == .playing)
    }

    /// A controller on the harness's fakes that gives up at the first failure (no retries).
    private func controllerWithoutRetries() -> PlaybackController {
        let controller = PlaybackController(
            api: ReefAPI(server: PlaybackHarness.server, transport: gate),
            engine: h.engine, audioSession: h.session, nowPlaying: h.nowPlaying, sleeper: h.sleeper,
            retryPolicy: RetryPolicy(delays: [])
        )
        controller.updatePolicy(TestPolicies.policy(sources: Self.allSources), for: PlaybackHarness.server)
        return controller
    }

    // MARK: - Before loading

    @Test func aSignedStreamLoadsOnlyAfterTheServerSaysItIsConnected() async throws {
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(h.engine.loads.isEmpty && h.controller.status == .loading)

        #expect(await gate.waitForRequests(1))
        let check = try #require(statusChecks.first)
        #expect(check.httpMethod == "GET" && check.httpBody == nil && check.url?.query() == nil)
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))

        #expect(await eventually { h.engine.loads.count == 1 })
        #expect(path(h.engine.lastURL) == "/api/stream/qb%3A101")
        #expect(h.engine.lastURL?.query() == nil)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)
        #expect(h.controller.status == .playing && h.engine.playCount == 1)
        // One status read and nothing else: no probe of the audio itself.
        #expect(gate.requests.count == 1)
    }

    @Test func anUnknownPolicyStillChecksTheSignedID() async {
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await answerCheck(qb: "not_connected"))
        #expect(await eventually { h.controller.status != .loading })
        #expect(h.engine.loads.isEmpty)
    }

    @Test func eachStateButConnectedFailsWithWhatToDoAndLoadsNothing() async {
        // Qobuz can't sign in from this app: every state but connected says what the server needs.
        let cases = [
            ("not_connected", Self.qobuzSetup),
            ("expired", Self.qobuzSetup),
            ("verification_required", Self.qobuzSetup),
            ("pending", Self.qobuzSetup),
            ("unavailable", "Qobuz isn't available right now. Try again in a moment."),
        ]
        for (state, message) in cases {
            let gate = GatedTransport()
            let h = PlaybackHarness(transport: gate)
            h.controller.updatePolicy(TestPolicies.policy(sources: Self.allSources), for: PlaybackHarness.server)
            h.controller.play([Self.qobuz], startingAt: 0)
            #expect(await gate.waitForRequests(1))
            #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: state)))
            #expect(await eventually { h.controller.status == .failed(message) }, "\(state)")
            #expect(h.engine.loads.isEmpty && !h.controller.wantsToPlay, "\(state)")
            #expect(h.sleeper.requested.isEmpty, "no automatic retry: \(state)")
        }
    }

    @Test func aConnectedRowOfAnOlderServerStillAsksForAServerUpdate() async {
        // An older server's connected row is a session on the retired gateway: nothing streams through it here.
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected", marked: false)))
        #expect(await eventually {
            h.controller.status == .failed(
                "Qobuz needs an updated Reef server before it plays from this app. Update Reef on the server, then try again.")
        })
        #expect(h.engine.loads.isEmpty && !h.controller.wantsToPlay && h.sleeper.requested.isEmpty)
    }

    @Test func playAfterConnectingChecksAgainAndStarts() async {
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await answerCheck(qb: "not_connected"))
        #expect(await eventually { h.controller.status != .loading })

        h.controller.play()
        #expect(await answerCheck(qb: "connected"))
        #expect(await eventually { h.engine.loads.count == 1 })
        #expect(statusChecks.count == 2)
        #expect(path(h.engine.lastURL) == "/api/stream/qb%3A101")
    }

    @Test func statusErrorsFailTruthfully() async {
        let password = ReefAPIError.httpStatus(401).errorDescription ?? ""
        let cases: [(status: Int, body: String, message: String)] = [
            (404, "", "This Reef server doesn't offer service connections yet. Update Reef on the server, then try again."),
            (200, #"{"connections":[\#(Self.row("am", "connected"))]}"#,
             "This Reef server doesn't offer service connections yet. Update Reef on the server, then try again."),
            (503, #"{"error":"Qobuz is busy","code":"provider_unavailable","provider":"qb","reason":"rate_limited","status":429,"retry_after":30,"retryable":true}"#,
             "Qobuz is busy Try again in 30 s."),
            (401, "", password),
            (200, #"{"connections":"nope"}"#, "The server's answer couldn't be read. Reef may need an update."),
            (503, "", "The server answered with HTTP 503."),
        ]
        for item in cases {
            let gate = GatedTransport()
            let h = PlaybackHarness(transport: gate)
            h.controller.updatePolicy(TestPolicies.policy(sources: Self.allSources), for: PlaybackHarness.server)
            h.controller.play([Self.qobuz], startingAt: 0)
            #expect(await gate.waitForRequests(1))
            #expect(gate.respond(host: Self.host, path: "/api/connections", status: item.status, body: item.body))
            #expect(await eventually { h.controller.status == .failed(item.message) }, "\(item.status) \(item.body)")
            #expect(h.engine.loads.isEmpty, "\(item.status) \(item.body)")
        }
    }

    @Test func aLibraryCopyIsNeverGated() {
        useAllSources()
        h.controller.play([Self.keptQobuz], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib102")
        #expect(h.controller.isStreamingLibraryCopy)
        #expect(gate.requests.isEmpty)

        // Qobuz itself switched off on the server: the copy still plays, still without a check.
        let off = PlaybackHarness(transport: gate)
        off.controller.updatePolicy(TestPolicies.policy(sources: ["yt", "nd"]), for: PlaybackHarness.server)
        off.controller.play([Self.keptQobuz], startingAt: 0)
        #expect(path(off.engine.lastURL) == "/api/stream/nd%3Alib102")
        #expect(gate.requests.isEmpty)
    }

    @Test func otherSourcesLoadAtOnceWithoutAnyCheck() {
        useAllSources()
        let tracks = ["aaaaaaaaaa1", "mc:3", "js:abc", "sc:9", "nd:two"].map {
            Track(id: $0, title: $0, artist: "A", duration: 100)
        }
        for (index, track) in tracks.enumerated() {
            h.controller.play([track], startingAt: 0)
            #expect(h.engine.loads.count == index + 1, "\(track.id)")
        }
        #expect(gate.requests.isEmpty)
    }

    @Test func aSourceTurnedOffFailsBeforeAnyCheck() {
        h.controller.updatePolicy(TestPolicies.policy(sources: ["yt", "nd"]), for: PlaybackHarness.server)
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(h.controller.status == .failed(
            "This song's source is turned off on the server. Turn it on in Reef's settings, or skip it."))
        #expect(gate.requests.isEmpty && h.engine.loads.isEmpty)
    }

    // MARK: - Races before loading

    @Test func aLateCheckAfterAnotherSelectionLoadsNothing() async {
        useAllSources()
        h.controller.play([Self.qobuz, Self.youTube], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.next()
        #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1")
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)

        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(h.engine.loads.count == 1 && h.controller.status == .playing)
        #expect(h.controller.currentTrack?.id == Self.youTube.id)
    }

    @Test func pauseDuringTheCheckLoadsNothingAndPlayChecksAgain() async {
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.pause()
        #expect(h.controller.status == .paused)

        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(h.engine.loads.isEmpty && h.engine.playCount == 0)
        #expect(h.controller.status == .paused && !h.controller.wantsToPlay)

        h.controller.play()
        #expect(await answerCheck(qb: "connected"))
        #expect(await eventually { h.engine.loads.count == 1 })
        #expect(statusChecks.count == 2)
    }

    @Test func aSeekOrQueueEditDuringTheCheckLeavesTheRowForPlay() async {
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.seek(to: 20)
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))
        #expect(await eventually { h.controller.status == .paused })
        #expect(h.engine.loads.isEmpty && !h.controller.wantsToPlay)

        h.controller.play()
        #expect(await answerCheck(qb: "connected"))
        #expect(await eventually { h.engine.loads.count == 1 })
        h.engine.emit(.ready(duration: 100))
        #expect(h.engine.seeks.last == 20)

        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.addToQueue([Self.youTube])
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))
        #expect(await eventually { h.controller.status == .paused })
        #expect(h.engine.loads.count == 1)
    }

    @Test func playDuringTheCheckStillStartsOnceConnected() async {
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.play()
        #expect(await answerCheck(qb: "connected"))
        #expect(await eventually { h.engine.loads.count == 1 })
        #expect(statusChecks.count == 1)
    }

    @Test func stopDuringTheCheckLoadsNothing() async {
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.stop()
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(h.engine.loads.isEmpty && h.controller.status == .idle)
    }

    @Test func aCheckFromBeforeAToBToALoadsNothing() async {
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.serverDidChange(to: ReefAPI(server: ServerAddress("http://b.test:5274")!, transport: gate))
        h.controller.serverDidChange(to: ReefAPI(server: PlaybackHarness.server, transport: gate))
        useAllSources()
        h.controller.play([Self.qobuz], startingAt: 0)
        #expect(await gate.waitForRequests(2))

        // The old check says connected, the new one doesn't: only the new one counts.
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(h.engine.loads.isEmpty && h.controller.status == .loading)
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "not_connected")))
        #expect(await eventually { h.controller.status != .loading })
        #expect(h.engine.loads.isEmpty)
    }

    @Test func aPolicyChangeDuringTheCheckChoosesTheStreamAgain() async {
        useAllSources(preferLibrary: false)
        h.controller.play([Self.keptQobuz], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        useAllSources(preferLibrary: true)
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))
        #expect(await eventually { h.engine.loads.count == 1 })
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib102")
        #expect(statusChecks.count == 1)
    }

    @Test func aFailedLibraryCopyChecksBeforeItsQobuzFallback() async {
        useAllSources()
        h.controller.play([Self.keptQobuz], startingAt: 0)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.failed("copy gone"))
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })
        h.sleeper.fireAll()
        #expect(await gate.waitForRequests(1))
        #expect(h.engine.loads.count == 1)
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "verification_required")))
        #expect(await eventually { h.controller.status == .failed(Self.qobuzSetup) })
        #expect(h.engine.loads.count == 1 && h.sleeper.requested.count == 1)
    }

    // MARK: - After a stream failure

    @Test func retriesStayAndTheFinalFailureAsksOnceMore() async {
        useAllSources()
        await startConnectedQobuz()
        for attempt in 1...3 {
            h.engine.emit(.failed("network"))
            #expect(h.controller.status == .retrying(attempt: attempt))
            #expect(await waitUntil { h.sleeper.pendingCount == 1 })
            h.sleeper.fireAll()
            // A retry of the stream just found connected loads without asking again.
            #expect(await waitUntil { h.engine.loads.count == attempt + 1 })
            #expect(statusChecks.count == 1)
            h.engine.emit(.ready(duration: 100))
        }
        #expect(h.sleeper.requested == [.seconds(1), .seconds(2), .seconds(4)])

        h.engine.emit(.failed("boom"))
        #expect(h.controller.status == .failed("boom") && !h.controller.wantsToPlay)
        #expect(await gate.waitForRequests(1))
        #expect(statusChecks.count == 2)
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "expired")))
        #expect(await eventually { h.controller.status == .failed(Self.qobuzSetup) })
        try? await Task.sleep(for: .milliseconds(30))
        #expect(statusChecks.count == 2 && gate.pendingCount == 0)
        #expect(h.engine.loads.count == 4 && h.sleeper.requested.count == 3)

        // AVPlayer reporting the same failure twice asks nothing more.
        h.engine.emit(.failed("boom"))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(statusChecks.count == 2)
    }

    @Test func aConnectedOrUnreadableDiagnosisKeepsThePlayersMessage() async {
        let controller = controllerWithoutRetries()
        await startConnectedQobuz(on: controller)
        h.engine.emit(.failed("decoder"))
        #expect(await answerCheck(qb: "connected"))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.status == .failed("decoder"))

        controller.play()
        #expect(await answerCheck(qb: "connected"))
        #expect(await eventually { h.engine.loads.count == 2 })
        h.engine.emit(.failed("decoder again"))
        #expect(await gate.waitForRequests(1))
        #expect(gate.fail(host: Self.host, path: "/api/connections", status: 500))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.status == .failed("decoder again"))
    }

    @Test func aDiagnosisOnlyFollowsASignedStream() async {
        let controller = controllerWithoutRetries()
        controller.play([Self.keptQobuz], startingAt: 0)
        h.engine.emit(.failed("library copy failed"))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(gate.requests.isEmpty && controller.status == .failed("library copy failed"))

        controller.play([Self.youTube], startingAt: 0)
        h.engine.emit(.failed("yt failed"))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(gate.requests.isEmpty && controller.status == .failed("yt failed"))
    }

    @Test func pauseDuringTheDiagnosisStaysPausedWithoutRetryOrLoad() async {
        let controller = controllerWithoutRetries()
        await startConnectedQobuz(on: controller)
        h.engine.emit(.failed("boom"))
        #expect(await gate.waitForRequests(1))
        let plays = h.engine.playCount
        controller.pause()
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "expired")))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.status == .failed("boom") && !controller.wantsToPlay)
        #expect(h.engine.loads.count == 1 && h.engine.playCount == plays && h.sleeper.requested.isEmpty)
    }

    @Test func aLateDiagnosisCannotReplaceANewerLoadsStatus() async {
        let controller = controllerWithoutRetries()
        await startConnectedQobuz(on: controller)
        h.engine.emit(.failed("boom"))
        #expect(await gate.waitForRequests(1))

        // Play again: a new load with its own check; the old diagnosis answers first.
        controller.play()
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "expired")))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.status == .loading && h.engine.loads.count == 1)
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "connected")))
        #expect(await eventually { h.engine.loads.count == 2 })
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)
        #expect(controller.status == .playing)
    }

    @Test func aDiagnosisFromBeforeAToBToAOrASeekChangesNothing() async {
        let controller = controllerWithoutRetries()
        await startConnectedQobuz(on: controller)
        h.engine.emit(.failed("boom"))
        #expect(await gate.waitForRequests(1))
        controller.seek(to: 5)
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "expired")))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.status == .failed("boom"))

        controller.play()
        #expect(await answerCheck(qb: "connected"))
        #expect(await eventually { h.engine.loads.count == 2 })
        h.engine.emit(.failed("boom"))
        #expect(await gate.waitForRequests(1))
        controller.serverDidChange(to: ReefAPI(server: ServerAddress("http://b.test:5274")!, transport: gate))
        controller.serverDidChange(to: ReefAPI(server: PlaybackHarness.server, transport: gate))
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(qb: "expired")))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.status == .idle && h.engine.loads.count == 2)
    }

    // MARK: - Policy refresh

    @Test func aPolicyRefreshChangesTheNextStreamWithoutStoppingTheCurrentOne() async {
        h.controller.play([Self.youTube, Self.keptQobuz], startingAt: 0)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)
        let stops = h.engine.stopCount

        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let load = Task { await StreamPolicyLoader().load(using: api, into: h.controller) { PlaybackHarness.server } }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: Self.host, path: "/api/sources",
                             body: #"[{"key":"yt","name":"YouTube"},{"key":"nd","name":"Library"},{"key":"qb","name":"Qobuz"}]"#))
        #expect(gate.succeed(host: Self.host, path: "/api/settings",
                             body: #"{"values":{"prefer_library":true,"yt_personalize":false,"ytmusic":true}}"#))
        await load.value
        #expect(h.controller.policy?.enabledSources == ["yt", "nd", "qb"])
        #expect(h.engine.loads.count == 1 && h.engine.stopCount == stops && h.controller.status == .playing)

        h.controller.next()
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib102")
        #expect(statusChecks.isEmpty)
    }

    @Test func aPolicyLoadFromBeforeAToBToAIsDropped() async {
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let loader = StreamPolicyLoader()
        let load = Task { await loader.load(using: api, into: h.controller) { PlaybackHarness.server } }
        #expect(await gate.waitForRequests(2))
        // The address left and came back while the answer was on its way.
        loader.serverDidChange()
        loader.serverDidChange()
        #expect(gate.succeed(host: Self.host, path: "/api/sources", body: #"[{"key":"nd","name":"Library"}]"#))
        #expect(gate.succeed(host: Self.host, path: "/api/settings",
                             body: #"{"values":{"prefer_library":true,"yt_personalize":false,"ytmusic":true}}"#))
        await load.value
        #expect(h.controller.policy == nil)
    }
}
