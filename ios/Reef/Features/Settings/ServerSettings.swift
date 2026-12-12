import Foundation
import Observation

/// The server the app talks to, persisted in `UserDefaults` (an address only; never credentials).
@MainActor
@Observable
final class ServerSettings {
    private(set) var address: ServerAddress

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let transport: any HTTPTransport

    static let addressKey = "serverAddress"

    init(defaults: UserDefaults, transport: any HTTPTransport) {
        self.defaults = defaults
        self.transport = transport
        address = defaults.string(forKey: Self.addressKey).flatMap(ServerAddress.init) ?? .default
    }

    var api: ReefAPI { ReefAPI(server: address, transport: transport) }

    /// Returns whether the address changed.
    @discardableResult
    func update(to newAddress: ServerAddress) -> Bool {
        guard newAddress != address else { return false }
        address = newAddress
        defaults.set(newAddress.text, forKey: Self.addressKey)
        return true
    }
}
