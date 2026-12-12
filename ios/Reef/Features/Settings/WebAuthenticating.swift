import AuthenticationServices
import SwiftUI

/// How a sign-in round trip ended. A callback is checked by `ProviderConnections` before anything is sent.
enum WebAuthenticationOutcome: Sendable {
    case callback(URL)
    /// The owner closed the page.
    case cancelled
    /// The page couldn't be shown or finish; the owner can still paste the callback link.
    case failed
}

/// Opens TIDAL's official sign-in page and waits for its `reef://provider-oauth/td` callback. Only an explicit Connect
/// or Sign In Again calls it; tests and UI fixtures substitute a fake that never touches the network.
@MainActor
protocol WebAuthenticating: AnyObject, Sendable {
    func authenticate(_ url: URL) async -> WebAuthenticationOutcome
}

/// The system sign-in sheet (`ASWebAuthenticationSession` through SwiftUI's `webAuthenticationSession`), in an
/// ephemeral browser session, completing on the `reef` scheme: the callback comes back to this call, so the app
/// registers no URL scheme and no other app can hand it one.
@MainActor
final class SystemWebAuthenticator: WebAuthenticating {
    private let session: WebAuthenticationSession

    init(session: WebAuthenticationSession) {
        self.session = session
    }

    func authenticate(_ url: URL) async -> WebAuthenticationOutcome {
        do {
            let callback = try await session.authenticate(using: url, callback: .customScheme(SessionGrant.callbackScheme),
                                                          preferredBrowserSession: .ephemeral, additionalHeaderFields: [:])
            return .callback(callback)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            return .cancelled
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed
        }
    }
}
