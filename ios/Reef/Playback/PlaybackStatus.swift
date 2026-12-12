enum PlaybackStatus: Equatable, Sendable {
    case idle
    case loading
    case buffering
    case playing
    case paused
    /// Waiting before reloading a failed stream (1-based attempt).
    case retrying(attempt: Int)
    /// Given up on the current track; Play tries it again from where it stopped.
    case failed(String)

    /// Short text for the UI.
    var label: String {
        switch self {
        case .idle: "Not playing"
        case .loading: "Loading"
        case .buffering: "Buffering"
        case .playing: "Playing"
        case .paused: "Paused"
        case .retrying(let attempt): "Retrying (\(attempt))"
        case .failed: "Couldn't play"
        }
    }
}
