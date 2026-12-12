import Foundation

/// The two clocks the player reads: wall time for the epoch seconds a listen report carries, and a monotonic
/// clock for how much time really passed between two progress callbacks. Tests drive a manual one.
@MainActor
protocol PlaybackClock: AnyObject {
    /// Wall-clock time.
    var now: Date { get }
    /// Monotonic seconds (unaffected by the user changing the clock).
    var uptime: Double { get }
}

@MainActor
final class SystemPlaybackClock: PlaybackClock {
    private let start = ContinuousClock.now

    var now: Date { Date() }

    var uptime: Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }
}
