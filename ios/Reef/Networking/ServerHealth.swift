import Foundation

/// The part of `GET /api/health` the connection screen shows.
struct ServerHealth: Decodable, Equatable, Sendable {
    /// `"ok"` when Reef itself answers.
    let reef: String
    /// The enabled source keys, e.g. `["yt", "sc", "sp"]`.
    let sources: [String]

    /// What the connection screen lists: providers only (an older server also names its library and retired ones).
    var providers: [String] { sources.filter(TrackID.providers.contains) }
}
