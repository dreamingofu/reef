/// What a `MediaEngine` reports about the item it loaded.
enum MediaEvent: Equatable, Sendable {
    /// The item can play. `duration` is in seconds when the media knows a finite one.
    case ready(duration: Double?)
    /// Audio is actually being rendered.
    case playing
    /// Playback wants to run but is waiting for data.
    case waiting
    /// Elapsed seconds.
    case progress(Double)
    /// A seek the controller asked for finished (or was overtaken by a newer one): progress is from after it now.
    case seekCompleted
    /// The item played to its end.
    case ended
    /// The item can't be played (network, server or decoder error).
    case failed(String)
}
