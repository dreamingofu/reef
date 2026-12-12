import Foundation

/// A typed error from one of the provider services (`{error, code, provider, reason, status, retry_after,
/// retryable, hint}`, docs/sources/connections.md): what to do about it, not just what happened.
struct ProviderFailure: Equatable, Sendable {
    let provider: ProviderKey
    /// `connection_required`, `verification_required`, `pending_state`, `provider_unavailable`, …
    let code: String
    let reason: String
    /// The gateway's HTTP status when there was one, else 0.
    let gatewayStatus: Int
    /// Seconds before trying again, 0 when unknown.
    let retryAfter: Int
    let retryable: Bool
    let message: String
    let hint: String?

    var needsConnect: Bool { code == "connection_required" && !needsSetup }
    var needsVerification: Bool { code == "verification_required" }
    /// The provider is configured on the Reef server first: Connect from this app can't help.
    var needsSetup: Bool { Self.setupReasons.contains(reason) }

    static let setupReasons: Set = ["setup_required", "client_id_required", "config_invalid"]

    var description: String {
        let name = provider.name
        // The server's own setup words are never shown: this app's fixed, provider-bound text is.
        if needsSetup {
            return ProviderSetup.text(for: provider, reason: reason)
        }
        switch code {
        case "connection_required":
            return "\(name) isn't connected. Connect \(name) in Settings."
        case "verification_required":
            return "\(name) asks to verify again. Choose Verify Again for \(name) in Settings."
        default:
            var text = [message, hint].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " ")
            if text.isEmpty {
                text = "\(name) couldn't do that."
            }
            if retryable, retryAfter > 0 {
                text += " Try again in \(retryAfter) s."
            }
            return text
        }
    }
}

extension ProviderFailure: Decodable {
    private enum CodingKeys: String, CodingKey {
        case provider, code, reason, status, retryable, error, hint
        case retryAfter = "retry_after"
    }

    /// Strict: once a body names a known provider, every typed field must have its type, or the error is unreadable.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decode(ProviderKey.self, forKey: .provider)
        code = try container.decode(String.self, forKey: .code)
        guard (1...64).contains(code.utf8.count), code.utf8.allSatisfy({ (0x61...0x7A).contains($0) || $0 == 0x5F }) else {
            throw DecodingError.dataCorruptedError(forKey: .code, in: container, debugDescription: "Not an error code")
        }
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        gatewayStatus = try container.decodeIfPresent(Int.self, forKey: .status) ?? 0
        retryAfter = max(0, min(try container.decodeIfPresent(Int.self, forKey: .retryAfter) ?? 0, 86_400))
        retryable = try container.decodeIfPresent(Bool.self, forKey: .retryable) ?? false
        message = String((try container.decodeIfPresent(String.self, forKey: .error) ?? "").prefix(300))
        hint = try container.decodeIfPresent(String.self, forKey: .hint).map { String($0.prefix(300)) }
    }

    /// The typed failure in an error body, nil when the body names no provider this app knows (an ordinary Reef
    /// error), or throws when it names one but its fields are malformed.
    static func decodeIfTyped(_ data: Data) throws -> ProviderFailure? {
        struct Probe: Decodable {
            let provider: String?
        }
        guard let probe = try? JSONDecoder().decode(Probe.self, from: data),
              let raw = probe.provider, ProviderKey(rawValue: raw) != nil
        else { return nil }
        return try JSONDecoder().decode(ProviderFailure.self, from: data)
    }
}
