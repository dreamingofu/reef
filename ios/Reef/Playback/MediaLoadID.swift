/// Identifies one `MediaEngine.load` call. Engine events carry it so the controller can drop callbacks that
/// belong to an item it has already replaced (a late failure or end of the previous track).
struct MediaLoadID: Hashable, Sendable {
    let rawValue: UInt64
}
