import Foundation

/// The provider services the server lists under `GET /api/connections` (`connection_api.PROVIDERS`): fixed, never a
/// server's choice.
enum ProviderKey: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case am, dz, qb, td

    var id: String { rawValue }

    var name: String {
        switch self {
        case .am: "Amazon Music"
        case .dz: "Deezer"
        case .qb: "Qobuz"
        case .td: "TIDAL"
        }
    }
}

/// What a provider still needs on the Reef server before it can connect (a row's `setup`, ios/DIRECT_PROVIDERS.md).
/// Only the reason is used, and only to pick this app's own fixed text: the server's `message` and `hint` are never
/// shown, opened or followed.
struct ProviderSetup: Equatable, Sendable {
    let reason: String
    let catalog: Bool?
    let fullAudio: Bool?

    /// What to do, fixed per provider: configured on the Reef server, never on this phone.
    func text(for key: ProviderKey) -> String {
        Self.text(for: key, reason: reason)
    }

    static func text(for key: ProviderKey, reason: String) -> String {
        switch key {
        case .td where reason == "client_id_required":
            "TIDAL needs your TIDAL app's client ID on this Reef server. Run Reef's TIDAL setup on the server and "
                + "restart Reef. Nothing is entered on this phone."
        case .td:
            "TIDAL's setup on this Reef server needs attention. Run Reef's TIDAL setup on the server again and "
                + "restart Reef."
        case .am:
            "Amazon Music needs approved Amazon Music API access for this Reef server. It can't connect until Amazon "
                + "grants it."
        case .qb:
            "Qobuz needs app keys issued by Qobuz for this Reef server. It can't connect until Qobuz issues them."
        case .dz:
            "Deezer needs a Deezer playback agreement for this Reef server. It can't connect until Deezer grants it."
        }
    }

    /// `[a-z0-9_]{1,64}`: a reason code, never free text.
    static func isReason(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count)
            && value.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F }
    }
}

/// One row of `GET /api/connections` (docs/sources/connections.md): public status only, never a secret or a token.
struct ProviderConnection: Decodable, Equatable, Identifiable, Sendable {
    enum State: String, Equatable, Sendable {
        case connected, pending, expired, unavailable
        case verificationRequired = "verification_required"
        case notConnected = "not_connected"
    }

    /// What the server holds for the account: `linked` only for a connected TIDAL row.
    enum Authorization: String, Equatable, Sendable {
        case unlinked = "none"
        case linked
    }

    /// What the row may do in this app, from the most to the least blocking.
    enum Availability: Equatable, Sendable {
        /// No `connection_service` marker: an older Reef server, whose Connect would still go through the retired
        /// gateway. Nothing is sent to it for this service.
        case needsServerUpdate
        /// A state, authorization or field this app can't trust.
        case unavailable
        /// Provider access is configured on the server first (fixed text).
        case setup(String)
        case connected
        /// TIDAL through its official sign-in page.
        case authorizable
    }

    /// The marker a Reef server with direct provider connections puts on every row.
    static let directService = "reef-direct-v1"

    let key: ProviderKey
    let state: State
    /// RFC 3339, or empty.
    let expiresAt: String
    /// When the pending sign-in stops accepting its callback (RFC 3339); empty unless `pending`.
    let pendingExpiresAt: String
    /// `connection_service`, or empty when the server sends none.
    let service: String
    let setup: ProviderSetup?
    let authorization: Authorization
    /// `playback: "unverified"`: the server checks each track when it plays; a linked account is no proof of audio.
    let playbackUnverified: Bool

    var id: ProviderKey { key }
    var name: String { key.name }
    var connected: Bool { state == .connected }
    var isDirect: Bool { service == Self.directService }

    var availability: Availability {
        guard isDirect else { return .needsServerUpdate }
        // A coherent setup row is shown as what it needs, even when its state is an explicit `unavailable`.
        if let setup { return .setup(setup.text(for: key)) }
        if state == .unavailable { return .unavailable }
        if state == .connected { return .connected }
        // Only TIDAL signs in from this app; the others need provider access on the server first.
        return key == .td ? .authorizable : .setup(ProviderSetup.text(for: key, reason: ""))
    }

    /// Whether Connect (or Sign In Again) may start for this row: a coherent, marked TIDAL row that isn't connected.
    var canAuthorize: Bool {
        availability == .authorizable
            && [.notConnected, .expired, .verificationRequired, .pending].contains(state)
    }

    /// Why this service's audio can't play now and what the owner can do about it; nil when it may play.
    var playbackProblem: String? {
        let name = key.name
        switch availability {
        case .connected:
            return nil
        case .needsServerUpdate:
            return "\(name) needs an updated Reef server before it plays from this app. Update Reef on the server, "
                + "then try again."
        case .unavailable:
            return "\(name) isn't available right now. Try again in a moment."
        case .setup(let text):
            return text
        case .authorizable:
            switch state {
            case .verificationRequired:
                return "\(name) asks to sign in again. Choose Sign In Again for \(name) in Settings, then try again."
            case .pending:
                return "\(name) is still waiting for its sign-in. Finish or cancel it in Settings, then try again."
            default:
                return "\(name) isn't linked. Sign in with \(name) in Settings, then try again."
            }
        }
    }

    init(key: ProviderKey, state: State, expiresAt: String = "", pendingExpiresAt: String = "",
         service: String = ProviderConnection.directService, setup: ProviderSetup? = nil,
         authorization: Authorization? = nil, playbackUnverified: Bool? = nil) {
        self.key = key
        self.state = state
        self.expiresAt = expiresAt
        self.pendingExpiresAt = pendingExpiresAt
        self.service = service
        self.setup = setup
        self.authorization = authorization ?? (key == .td && state == .connected ? .linked : .unlinked)
        self.playbackUnverified = playbackUnverified ?? (key == .td)
    }

    private enum CodingKeys: String, CodingKey {
        case key, state, connected, setup, authorization, playback
        case expiresAt = "expires_at"
        case pendingExpiresAt = "pending_expires_at"
        case service = "connection_service"
    }

    private enum SetupKeys: String, CodingKey {
        case reason, catalog
        case fullAudio = "full_audio"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(ProviderKey.self, forKey: .key)
        let rawState = try container.decode(String.self, forKey: .state)
        expiresAt = try container.decodeIfPresent(String.self, forKey: .expiresAt) ?? ""
        pendingExpiresAt = try container.decodeIfPresent(String.self, forKey: .pendingExpiresAt) ?? ""
        if let connected = try container.decodeIfPresent(Bool.self, forKey: .connected),
           connected != (rawState == State.connected.rawValue) {
            throw DecodingError.dataCorruptedError(forKey: .connected, in: container,
                                                   debugDescription: "connected contradicts state")
        }
        // A wrongly typed marker is no marker: the row is then an older server's, never a direct one.
        service = ((try? container.decodeIfPresent(String.self, forKey: .service)) ?? nil) ?? ""
        let rawAuthorization = (try? container.decodeIfPresent(String.self, forKey: .authorization)) ?? nil
        let rawPlayback = (try? container.decodeIfPresent(String.self, forKey: .playback)) ?? nil
        var coherent = container.contains(.authorization) == (rawAuthorization != nil)
            && container.contains(.playback) == (rawPlayback != nil)

        // A state, authorization or playback a newer server adds is shown as unavailable rather than failing the list.
        let knownState = State(rawValue: rawState)
        var state = knownState ?? .unavailable
        var authorization = Authorization.unlinked
        if let rawAuthorization {
            if let known = Authorization(rawValue: rawAuthorization) {
                authorization = known
            } else {
                coherent = false
            }
        }
        let playback = rawPlayback ?? ""
        coherent = coherent && ["", "unverified", "none"].contains(playback)

        var setup: ProviderSetup?
        if container.contains(.setup), (try? container.decodeNil(forKey: .setup)) != true {
            if let fields = try? container.nestedContainer(keyedBy: SetupKeys.self, forKey: .setup),
               let reason = (try? fields.decode(String.self, forKey: .reason)), ProviderSetup.isReason(reason),
               let catalog = try? fields.decodeIfPresent(Bool.self, forKey: .catalog),
               let fullAudio = try? fields.decodeIfPresent(Bool.self, forKey: .fullAudio) {
                setup = ProviderSetup(reason: reason, catalog: catalog, fullAudio: fullAudio)
            } else {
                coherent = false
            }
        }
        if let setup {
            // Setup means it can't connect yet; a TIDAL-only reason on another provider is another provider's field.
            // Setup on a state this app doesn't know is no guidance it can trust.
            coherent = coherent && knownState != nil && state != .connected
                && (setup.reason != "client_id_required" || key == .td)
        }
        if authorization == .linked {
            coherent = coherent && key == .td && state == .connected
        }
        if service == Self.directService, key == .td, state == .connected {
            // A direct TIDAL connection is a linked account whose playback the server still checks per track.
            coherent = coherent && authorization == .linked && playback == "unverified"
        }
        if !coherent {
            state = .unavailable
            setup = nil
        }
        self.state = state
        self.setup = setup
        self.authorization = coherent ? authorization : .unlinked
        playbackUnverified = playback == "unverified"
    }
}

/// `GET /api/connections`: the rows this app knows, in its own order; a key only a newer server has is left out.
struct ConnectionList: Decodable, Sendable {
    let connections: [ProviderConnection]
    /// Keys the server listed more than once: their rows are shown (the first) but never acted on.
    let repeatedKeys: Set<ProviderKey>

    private enum CodingKeys: String, CodingKey {
        case connections
    }

    private struct Row: Decodable {
        let connection: ProviderConnection?

        private enum CodingKeys: String, CodingKey {
            case key
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let key = try container.decode(String.self, forKey: .key)
            connection = ProviderKey(rawValue: key) == nil ? nil : try ProviderConnection(from: decoder)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rows = try container.decode([Row].self, forKey: .connections).compactMap(\.connection)
        var byKey: [ProviderKey: ProviderConnection] = [:]
        var repeated: Set<ProviderKey> = []
        for row in rows {
            if byKey[row.key] == nil {
                byKey[row.key] = row
            } else {
                repeated.insert(row.key)
            }
        }
        connections = ProviderKey.allCases.compactMap { byKey[$0] }
        repeatedKeys = repeated
    }
}

/// `POST /api/connections/<key>/connect`: the row, plus TIDAL's official sign-in page and its OAuth state when
/// pending. Only a pending TIDAL row may carry a page.
struct ConnectionStart: Decodable, Sendable {
    let connection: ProviderConnection
    let authURL: String?
    let state: String?

    private enum CodingKeys: String, CodingKey {
        case connection, state
        case authURL = "auth_url"
    }

    /// An already connected row, answered without asking the server to start anything.
    init(connected connection: ProviderConnection) {
        self.connection = connection
        authURL = nil
        state = nil
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        connection = try container.decode(ProviderConnection.self, forKey: .connection)
        authURL = try container.decodeIfPresent(String.self, forKey: .authURL)
        state = try container.decodeIfPresent(String.self, forKey: .state)
        guard (authURL == nil) == (state == nil) else {
            throw DecodingError.dataCorruptedError(forKey: .state, in: container,
                                                   debugDescription: "auth_url and state come together")
        }
        guard authURL == nil || (connection.key == .td && connection.state == .pending) else {
            throw DecodingError.dataCorruptedError(forKey: .authURL, in: container,
                                                   debugDescription: "Only a pending TIDAL row has a sign-in page")
        }
    }
}

/// `POST .../complete` and `DELETE /api/connections/<key>`: the row after the change.
struct ConnectionAnswer: Decodable, Sendable {
    let connection: ProviderConnection
}

/// `DELETE /api/connections/<key>/pending`: the row, and whether that sign-in was the live one.
struct PendingCancelAnswer: Decodable, Sendable {
    let connection: ProviderConnection
    let cancelled: Bool
}

/// Why this app sent no Connect (or no callback) to the server: decided on the phone, before any POST.
enum ConnectionRefusal: Error, Equatable, LocalizedError, Sendable {
    /// The server's fresh row has no `reef-direct-v1` marker, or isn't there, or is there twice.
    case serverNeedsUpdate(ProviderKey)
    case setupRequired(ProviderKey, String)
    case unavailable(ProviderKey)
    /// The Connect was cancelled, or the server changed, while its status check was out.
    case superseded
    /// The server answered with a sign-in page that isn't TIDAL's official one for this sign-in.
    case unverifiedPage(ProviderKey)
    /// A sign-in callback (state or code) that isn't for this app's pending TIDAL sign-in.
    case unusableCallback(ProviderKey)

    /// Found by Connect's fresh status read: the rows the screen shows are outdated.
    var cameFromStatusCheck: Bool {
        switch self {
        case .serverNeedsUpdate, .setupRequired, .unavailable: true
        case .superseded, .unverifiedPage, .unusableCallback: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .serverNeedsUpdate(let key):
            "This Reef server doesn't offer direct \(key.name) connections yet. Update Reef on the server, then try "
                + "again."
        case .setupRequired(_, let text):
            text
        case .unavailable(let key):
            "\(key.name) isn't available right now. Try again in a moment."
        case .superseded:
            "The connection was cancelled."
        case .unverifiedPage(let key):
            "The \(key.name) sign-in page couldn't be checked. Try again."
        case .unusableCallback(let key):
            "That isn't a \(key.name) sign-in link for Reef."
        }
    }
}
