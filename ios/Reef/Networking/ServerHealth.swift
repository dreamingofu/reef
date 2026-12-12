import Foundation

/// The part of `GET /api/health` the connection screen shows.
struct ServerHealth: Decodable, Equatable, Sendable {
    /// `"ok"` when Reef itself answers.
    let reef: String
    /// The enabled source keys, e.g. `["yt", "mc", "nd"]`.
    let sources: [String]
}
