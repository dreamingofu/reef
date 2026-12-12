import Foundation
import Testing
@testable import Reef

/// The player and a direct (`reef-direct-v1`) server's TIDAL row: a linked account lets the stream load (the server
/// still checks each track; a link is no proof of audio), anything else says what to do in this app's fixed words and
/// loads nothing, and a command during the check leaves the row paused for the listener's own Play.
@MainActor
struct DirectConnectionPlaybackTests {
    private let gate = GatedTransport()
    private let h: PlaybackHarness

    private static let tidal = Track(id: "td:201", title: "T", artist: "T", duration: 100)
    private static let host = "reef.test"
    private static let allSources: Set<String> = ["yt", "nd", "am", "dz", "qb", "td"]

    init() {
        h = PlaybackHarness(transport: gate)
        h.controller.updatePolicy(TestPolicies.policy(sources: Self.allSources), for: PlaybackHarness.server)
    }

    private static func list(td: String) -> String {
        let others = ["am", "dz", "qb"].map {
            #"{"key":"\#($0)","state":"not_connected","connected":false,"connection_service":"reef-direct-v1","setup":{"reason":"provider_access_required","catalog":true,"full_audio":false,"message":"Open https://evil.test"}}"#
        }
        return #"{"connections":[\#(others.joined(separator: ",")),\#(td)]}"#
    }

    private static func tidalRow(_ state: String, authorization: String? = nil, extra: String = "") -> String {
        let linked = authorization ?? (state == "connected" ? "linked" : "none")
        return #"{"key":"td","state":"\#(state)","connected":\#(state == "connected"),"expires_at":"","pending_expires_at":"","connection_service":"reef-direct-v1","authorization":"\#(linked)","playback":"unverified"\#(extra)}"#
    }

    private func answerCheck(_ row: String) async -> Bool {
        guard await gate.waitForRequests(1) else { return false }
        return gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(td: row))
    }

    @Test func aLinkedAccountLoadsTheStreamForTheServerToCheck() async {
        h.controller.play([Self.tidal], startingAt: 0)
        #expect(await answerCheck(Self.tidalRow("connected")))
        #expect(await eventually { h.engine.loads.count == 1 })
        #expect(h.engine.lastURL?.path(percentEncoded: true) == "/api/stream/td%3A201")
    }

    @Test func eachOtherStateSaysWhatToDoAndLoadsNothing() async {
        let cases = [
            (Self.tidalRow("not_connected"), "TIDAL isn't linked. Sign in with TIDAL in Settings, then try again."),
            (Self.tidalRow("expired"), "TIDAL isn't linked. Sign in with TIDAL in Settings, then try again."),
            (Self.tidalRow("verification_required"),
             "TIDAL asks to sign in again. Choose Sign In Again for TIDAL in Settings, then try again."),
            (Self.tidalRow("pending"),
             "TIDAL is still waiting for its sign-in. Finish or cancel it in Settings, then try again."),
            (Self.tidalRow("not_connected", extra: #","setup":{"reason":"client_id_required","catalog":true,"full_audio":false}"#),
             ProviderSetup.text(for: .td, reason: "client_id_required")),
            // A connected direct row that isn't a linked account, or claims more than unverified playback.
            (Self.tidalRow("connected", authorization: "none"), "TIDAL isn't available right now. Try again in a moment."),
            (Self.tidalRow("connected").replacing(#""playback":"unverified""#, with: #""playback":"verified""#),
             "TIDAL isn't available right now. Try again in a moment."),
        ]
        for (row, message) in cases {
            let gate = GatedTransport()
            let h = PlaybackHarness(transport: gate)
            h.controller.updatePolicy(TestPolicies.policy(sources: Self.allSources), for: PlaybackHarness.server)
            h.controller.play([Self.tidal], startingAt: 0)
            #expect(await gate.waitForRequests(1))
            #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(td: row)))
            #expect(await eventually { h.controller.status == .failed(message) }, "\(row)")
            #expect(h.engine.loads.isEmpty && !h.controller.wantsToPlay, "\(row)")
            #expect(h.sleeper.requested.isEmpty, "no automatic retry: \(row)")
        }
        #expect(ProviderSetup.text(for: .td, reason: "client_id_required").contains("Reef server"))
    }

    @Test func aProviderNeedingSetupNeverShowsTheServersText() async {
        let amazon = Track(id: "am:B000000001", title: "A", artist: "A", duration: 100)
        h.controller.play([amazon], startingAt: 0)
        #expect(await answerCheck(Self.tidalRow("connected")))
        #expect(await eventually { h.controller.status == .failed(ProviderSetup.text(for: .am, reason: "")) })
        if case .failed(let message) = h.controller.status {
            #expect(!message.contains("evil.test"))
        }
        #expect(h.engine.loads.isEmpty)
    }

    @Test func aCommandDuringTheCheckStaysPausedWithoutResumingByItself() async throws {
        h.controller.play([Self.tidal], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.seek(to: 30)  // a newer command than the Play that started the check
        #expect(gate.succeed(host: Self.host, path: "/api/connections", body: Self.list(td: Self.tidalRow("connected"))))
        #expect(await eventually { h.controller.status == .paused })
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.engine.loads.isEmpty && h.engine.playCount == 0 && !h.controller.wantsToPlay)
        #expect(h.controller.status == .paused && gate.pendingCount == 0)

        // Only the listener's own Play checks again and starts.
        h.controller.play()
        #expect(await answerCheck(Self.tidalRow("connected")))
        #expect(await eventually { h.engine.loads.count == 1 })
    }
}
