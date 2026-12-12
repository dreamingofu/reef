import Foundation

enum ReefAPIError: Error, Equatable, LocalizedError {
    case notHTTP
    /// An HTTP error without Reef's JSON error body.
    case httpStatus(Int)
    /// An HTTP error with Reef's `{error, hint}` body (`errors.payload`, or a route's own message).
    case server(status: Int, message: String, hint: String?)
    /// An HTTP error with a signed-gateway service's typed body: what to do comes first (Connect, Verify again,
    /// retry later), never Reef's own password or YouTube guidance.
    case provider(status: Int, ProviderFailure)
    case decoding(String)

    var status: Int? {
        switch self {
        case .httpStatus(let status), .server(let status, _, _), .provider(let status, _): status
        case .notHTTP, .decoding: nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .notHTTP:
            "The server didn't answer over HTTP."
        case .provider(_, let failure):
            failure.description
        case .httpStatus(401), .server(401, _, _):
            "The server asks for a password, which this app doesn't support. Connect over Tailscale, where Reef needs none."
        case .httpStatus(403):
            "Reef refused the request. It only answers on Tailscale: turn Tailscale on and check the address in Settings."
        case .server(_, let message, let hint):
            [message, hint].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " ")
        case .httpStatus(let code):
            "The server answered with HTTP \(code)."
        case .decoding:
            "The server's answer couldn't be read. Reef may need an update."
        }
    }

    /// What to show for any error a request threw: the API's own text, or what a connection failure means here.
    static func message(for error: any Error) -> String {
        if let error = error as? ReefAPIError {
            return error.errorDescription ?? "Something went wrong."
        }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "You're offline. Reef loads again once you're back online."
            case .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "Can't reach Reef. Is the server running, and is Tailscale on?"
            case .appTransportSecurityRequiresSecureConnection:
                return "This address needs https://. Change it in Settings."
            default:
                break
            }
        }
        return error.localizedDescription
    }

    /// Whether a write that threw this may still have happened on the server: anything but a definite refusal
    /// (a 4xx answer). Such writes are never retried; the caller reloads what the server has instead.
    static func isAmbiguous(_ error: any Error) -> Bool {
        guard let status = (error as? ReefAPIError)?.status else { return true }
        return !(400..<500).contains(status)
    }
}
