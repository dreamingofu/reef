/// Waits between playback retries. Tests substitute a sleeper they release by hand.
@MainActor
protocol Sleeper: AnyObject {
    /// Throws `CancellationError` when the waiting task is cancelled.
    func sleep(for duration: Duration) async throws
}
