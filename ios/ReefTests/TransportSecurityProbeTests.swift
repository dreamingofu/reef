import Foundation
import Testing

/// Opt-in: what App Transport Security does with the app's real Info.plist (hosted tests run inside Reef.app).
/// Runs only when `REEF_PROBE_HTTP` is set; prints one `REEF_ATS` line per URL for URLSession and AVPlayer.
@MainActor
struct TransportSecurityProbeTests {
    nonisolated static let urls = ProbeTargets.parse("REEF_PROBE_HTTP")

    @Test(.enabled(if: !urls.isEmpty))
    func plainHTTPRequests() async {
        let session = URLSession(configuration: .ephemeral)
        for (label, url) in Self.urls {
            do {
                let (_, response) = try await session.data(from: url)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                print("REEF_ATS urlsession \(label) ok status=\(status)")
            } catch {
                let ns = error as NSError
                print("REEF_ATS urlsession \(label) error=\(ns.domain) \(ns.code) \(ns.localizedDescription)")
            }
        }
    }
}
