#if DEBUG
import Foundation

/// TIDAL's sign-in page under UI fixtures: never opens a browser or touches the network. `complete` answers with
/// the callback for the page's own state, `deny` with TIDAL's `access_denied` error callback for it, `hold` waits
/// until the app cancels it (the owner then pastes the link or taps Cancel), `cancel` is the owner closing the
/// page, `fail` a page that couldn't finish.
@MainActor
final class FixtureWebAuthenticator: WebAuthenticating {
    private let mode: String
    private var codes = 0

    init(mode: String) {
        self.mode = mode
    }

    func authenticate(_ url: URL) async -> WebAuthenticationOutcome {
        switch mode {
        case "hold":
            do {
                try await Task.sleep(for: .seconds(3600))
            } catch {
                return .cancelled
            }
            return .failed
        case "cancel":
            try? await Task.sleep(for: .milliseconds(400))
            return .cancelled
        case "fail":
            return .failed
        case "deny":
            try? await Task.sleep(for: .milliseconds(400))
            guard let state = Self.state(of: url) else { return .failed }
            return URL(string: SessionGrant.callbackPrefix + "error=access_denied&state=\(state)")
                .map(WebAuthenticationOutcome.callback) ?? .failed
        default:
            try? await Task.sleep(for: .milliseconds(400))
            guard let state = Self.state(of: url) else { return .failed }
            codes += 1
            return URL(string: SessionGrant.callbackPrefix + "state=\(state)&code=fixture-code-\(codes)")
                .map(WebAuthenticationOutcome.callback) ?? .failed
        }
    }

    /// The page's OAuth `state`, which TIDAL sends back with the callback.
    private static func state(of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
    }
}
#endif
