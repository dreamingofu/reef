import Foundation
import Testing
@testable import Reef

struct TransportSecurityPolicyTests {
    @Test func theAppAllowsPlainHTTPOnlyToTheTailnetIP() {
        #expect(TransportSecurityPolicy.main.insecureHosts == ["100.78.71.110"])
        let info = Bundle.main.infoDictionary?["NSAppTransportSecurity"] as? [String: Any]
        #expect(info?["NSAllowsArbitraryLoads"] == nil)
        #expect(info?["NSAllowsArbitraryLoadsForMedia"] == nil)
        #expect(info?["NSAllowsLocalNetworking"] == nil)
    }

    @Test func parsesOnlyInsecureHTTPExceptions() {
        let policy = TransportSecurityPolicy(infoDictionary: ["NSAppTransportSecurity": [
            "NSExceptionDomains": [
                "100.78.71.110": ["NSExceptionAllowsInsecureHTTPLoads": true],
                "tls12.example": ["NSExceptionMinimumTLSVersion": "TLSv1.2"],
            ],
        ]])
        #expect(policy.insecureHosts == ["100.78.71.110"])
    }

    @Test(arguments: [
        ("http://100.78.71.110:5274", true),
        ("https://phone.tail.ts.net", true),
        ("http://127.0.0.1:5399", true),
        ("http://localhost:5274", true),
        ("http://100.78.71.111:5274", false),
        ("http://phone.tail.ts.net:5274", false),
    ])
    func allowsHTTPSAndListedHosts(address: String, allowed: Bool) throws {
        let policy = TransportSecurityPolicy(insecureHosts: ["100.78.71.110"])
        #expect(policy.allows(try #require(ServerAddress(address))) == allowed)
    }

    @MainActor
    @Test func theSettingsScreenRefusesABlockedHostWithoutChangingTheServer() async throws {
        let defaults = try #require(UserDefaults(suiteName: "reef-tests-\(UUID().uuidString)"))
        let settings = ServerSettings(defaults: defaults, transport: FakeTransport())
        let harness = PlaybackHarness()
        harness.startPlaying()
        let model = ConnectionModel(policy: TransportSecurityPolicy(insecureHosts: ["100.78.71.110"]))
        model.draft = "http://192.168.1.20:5274"

        await model.apply(settings: settings) { harness.controller.serverDidChange(to: settings.api) }

        #expect(model.validationMessage?.contains("https://") == true)
        #expect(settings.address == .default)
        #expect(harness.controller.status == .playing)
    }
}
