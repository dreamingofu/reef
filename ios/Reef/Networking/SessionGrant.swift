import Foundation

/// TIDAL's official OAuth sign-in round trip, checked on the phone before anything is opened or sent
/// (ios/DIRECT_PROVIDERS.md): the authorize page Connect may open, and the `reef://provider-oauth/td` callback it
/// comes back with. Nothing else is accepted: the retired gateway's pages and `reef://session-grant` links, other
/// hosts and other providers are always refused.
enum SessionGrant {
    static let callbackScheme = "reef"
    static let redirectURI = "reef://provider-oauth/td"
    static let callbackPrefix = redirectURI + "?"
    static let authorizePrefix = "https://login.tidal.com/authorize?"
    static let authorizeHost = "login.tidal.com"
    static let authorizePath = "/authorize"
    static let scope = "user.read playback"
    static let codeLimit = 2048
    static let urlLimit = 4096
    static let callbackLimit = 8192
    static let descriptionLimit = 1024

    /// A checked callback for one sign-in state. The code is a one-time secret: never logged, stored or shown.
    struct Callback: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let state: String
        let outcome: Outcome

        var description: String { "SessionGrant.Callback(state: \(state), outcome: \(outcome))" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: ["state": state, "outcome": outcome.description]) }
    }

    enum Outcome: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        /// The authorization code, for the server's token exchange.
        case code(String)
        /// TIDAL answered with an OAuth error: shown only as this app's fixed text, never the provider's.
        case denied(Denial)

        var description: String {
            switch self {
            case .code: "code(<redacted>)"
            case .denied(let denial): "denied(\(denial))"
            }
        }

        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: ["outcome": description]) }
    }

    enum Denial: Sendable, Equatable {
        /// `access_denied`: the owner declined.
        case accessDenied
        /// Any other OAuth error code.
        case failed

        func message(for key: ProviderKey) -> String {
            switch self {
            case .accessDenied: "\(key.name) sign-in was declined. Choose Connect to try again."
            case .failed: "\(key.name) sign-in didn't finish. Choose Connect to try again."
            }
        }
    }

    enum Refusal: Error, Equatable, Sendable {
        /// Not `reef://provider-oauth/td?…` exactly (another scheme, host, path, port, user, fragment, characters,
        /// or a legacy `reef://session-grant` link).
        case notACallback
        case tooLong
        /// A field other than state and code (or error, error_description), a percent-encoded field name, or code
        /// and error together.
        case unknownField
        case duplicateField
        case missingField
        case malformedState
        case malformedCode
        case malformedError
    }

    /// Parses a callback strictly: `reef://provider-oauth/td?` then exactly `state` and `code`, or `error` and
    /// `state` (with an optional `error_description`), each once, in any order; printable ASCII only (so no
    /// fragment, no spaces, no control characters), bounded sizes, well-formed percent escapes.
    static func parse(_ text: String) throws(Refusal) -> Callback {
        guard text.utf8.count <= callbackLimit else { throw .tooLong }
        guard text.hasPrefix(callbackPrefix), text.utf8.allSatisfy(isVisible), !text.contains("#") else {
            throw .notACallback
        }
        var fields: [String: String] = [:]
        for part in text.dropFirst(callbackPrefix.count).split(separator: "&", omittingEmptySubsequences: false) {
            guard let equals = part.firstIndex(of: "=") else { throw .notACallback }
            let name = String(part[..<equals])
            guard ["state", "code", "error", "error_description"].contains(name) else { throw .unknownField }
            guard fields[name] == nil else { throw .duplicateField }
            guard let value = String(part[part.index(after: equals)...]).removingPercentEncoding else {
                throw .notACallback
            }
            fields[name] = value
        }
        guard let state = fields["state"] else { throw .missingField }
        guard isState(state) else { throw .malformedState }
        if let code = fields["code"] {
            guard fields.count == 2 else { throw .unknownField }
            guard isCode(code) else { throw .malformedCode }
            return Callback(state: state, outcome: .code(code))
        }
        guard let error = fields["error"] else { throw .missingField }
        guard (1...64).contains(error.utf8.count), error.utf8.allSatisfy({ (0x61...0x7A).contains($0) || $0 == 0x5F }),
              fields["error_description"].map({
                  $0.utf8.count <= descriptionLimit && $0.utf8.allSatisfy { (0x20..<0x7F).contains($0) }
              }) ?? true
        else { throw .malformedError }
        return Callback(state: state, outcome: .denied(error == "access_denied" ? .accessDenied : .failed))
    }

    /// `[A-Za-z0-9_-]{43}`: 32 random bytes in unpadded base64url, the OAuth state (and the PKCE challenge's shape).
    static func isState(_ value: String) -> Bool {
        value.utf8.count == 43 && value.utf8.allSatisfy { isAlphanumeric($0) || $0 == 0x2D || $0 == 0x5F }
    }

    /// 1 to 2048 visible ASCII characters (no whitespace), after percent decoding.
    static func isCode(_ value: String) -> Bool {
        (1...codeLimit).contains(value.utf8.count) && value.utf8.allSatisfy(isVisible)
    }

    /// The page to open when `text` is TIDAL's official authorize page for this sign-in: `https://login.tidal.com/
    /// authorize` exactly (no port, user, fragment or backslash), with exactly `response_type=code`, a client ID,
    /// `redirect_uri=reef://provider-oauth/td`, `scope=user.read playback`, `code_challenge_method=S256`, a
    /// challenge and `state` equal to the pending state. Only TIDAL signs in this way.
    static func verifiedAuthorizePage(_ text: String, state: String, for key: ProviderKey) -> URL? {
        guard key == .td, isState(state), (1...urlLimit).contains(text.utf8.count), text.utf8.allSatisfy(isVisible),
              !text.contains("#"), !text.contains("\\"), text.hasPrefix(authorizePrefix),
              let components = URLComponents(string: text),
              components.scheme == "https", components.percentEncodedHost == authorizeHost, components.port == nil,
              components.user == nil, components.password == nil, components.fragment == nil,
              components.percentEncodedPath == authorizePath,
              let query = components.percentEncodedQuery
        else { return nil }
        let names: Set = ["response_type", "client_id", "redirect_uri", "scope", "code_challenge_method",
                          "code_challenge", "state"]
        var fields: [String: String] = [:]
        for part in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard let equals = part.firstIndex(of: "=") else { return nil }
            let name = String(part[..<equals])
            // Form encoding, as the server's urlencode wrote it.
            let raw = String(part[part.index(after: equals)...]).replacing("+", with: " ")
            guard names.contains(name), fields[name] == nil, let value = raw.removingPercentEncoding,
                  value.utf8.allSatisfy({ (0x20..<0x7F).contains($0) })
            else { return nil }
            fields[name] = value
        }
        guard fields.count == names.count,
              fields["response_type"] == "code",
              fields["client_id"].map(isClientID) == true,
              fields["redirect_uri"] == redirectURI,
              fields["scope"] == scope,
              fields["code_challenge_method"] == "S256",
              fields["code_challenge"].map(isState) == true,
              fields["state"] == state
        else { return nil }
        return URL(string: text)
    }

    /// `[A-Za-z0-9._~-]{8,128}`, a TIDAL app's public client ID.
    static func isClientID(_ value: String) -> Bool {
        (8...128).contains(value.utf8.count)
            && value.utf8.allSatisfy { isAlphanumeric($0) || [0x2E, 0x5F, 0x7E, 0x2D].contains($0) }
    }

    private static func isVisible(_ byte: UInt8) -> Bool {
        (0x21..<0x7F).contains(byte)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }
}
