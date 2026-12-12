import Foundation

/// A validated Reef server base URL: http or https, a host, an optional port and path prefix, and nothing else.
/// User info is refused so a password can never end up stored in settings or in a stream URL.
struct ServerAddress: Hashable, Sendable {
    static let defaultText = "http://100.78.71.110:5274"

    static let `default`: ServerAddress = {
        guard let address = ServerAddress(defaultText) else {
            fatalError("The built-in server address must be valid.")
        }
        return address
    }()

    let baseURL: URL

    init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil
        else { return nil }
        components.scheme = scheme
        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        guard let url = components.url else { return nil }
        baseURL = url
    }

    /// The text shown in the settings field.
    var text: String { baseURL.absoluteString }
}
