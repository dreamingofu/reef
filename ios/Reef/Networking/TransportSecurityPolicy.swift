import Foundation

/// The plain-HTTP hosts App Transport Security lets the app reach: the exact exception domains in Info.plist (only
/// Reef's tailnet IP) and loopback. Any other server needs https, so the settings screen refuses it up front
/// instead of letting every request fail with `NSURLErrorAppTransportSecurityRequiresSecureConnection`.
struct TransportSecurityPolicy: Sendable {
    let insecureHosts: Set<String>

    static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    static let main = TransportSecurityPolicy(infoDictionary: Bundle.main.infoDictionary ?? [:])

    init(insecureHosts: Set<String>) {
        self.insecureHosts = insecureHosts
    }

    init(infoDictionary: [String: Any]) {
        let ats = infoDictionary["NSAppTransportSecurity"] as? [String: Any]
        let domains = ats?["NSExceptionDomains"] as? [String: [String: Any]] ?? [:]
        insecureHosts = Set(domains.compactMap { host, settings in
            settings["NSExceptionAllowsInsecureHTTPLoads"] as? Bool == true ? host.lowercased() : nil
        })
    }

    func allows(_ address: ServerAddress) -> Bool {
        guard address.baseURL.scheme == "http" else { return true }
        let host = (address.baseURL.host(percentEncoded: false) ?? "").lowercased()
        return insecureHosts.contains(host) || Self.loopbackHosts.contains(host)
    }

    /// What to tell the listener when `allows` is false.
    var refusalMessage: String {
        let hosts = insecureHosts.sorted().joined(separator: ", ")
        return hosts.isEmpty
            ? "Use an https:// address."
            : "Plain http:// only works for \(hosts). Use an https:// address for other servers."
    }
}
