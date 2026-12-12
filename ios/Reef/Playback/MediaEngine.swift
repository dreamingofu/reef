import Foundation

/// The media pipeline under `PlaybackController`: `AVPlayerEngine` in the app, scripted fakes in tests and UI
/// fixtures. An engine only does what it is told; every decision (retry, advance, resume) is the controller's.
@MainActor
protocol MediaEngine: AnyObject {
    var onEvent: ((MediaLoadID, MediaEvent) -> Void)? { get set }

    /// Replaces the current item. Events for it carry `id`.
    func load(_ url: URL, id: MediaLoadID)
    func play()
    func pause()
    /// Reports `seekCompleted` for this seek once it is done or overtaken.
    func seek(to seconds: Double)
    /// Drops the current item; no more events arrive for it.
    func stop()
}
