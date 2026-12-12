import UIKit

/// Names one stretch of extra running time the system granted after the app left the foreground.
struct BackgroundTaskToken: Hashable, Sendable {
    let rawValue: Int
}

/// Asks the system to keep the app running a little while after it leaves the foreground, so work already started
/// (a listen report) is not cut off by suspension. The system bounds the time. Tests substitute a recorder.
@MainActor
protocol BackgroundTaskRunning: AnyObject {
    /// Starts a stretch of background time, or nil when the system grants none. `expired` runs on the main actor
    /// when the time is up; the caller must then `end` the token.
    func begin(_ name: String, expired: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken?
    /// Gives the time back. Called exactly once per token.
    func end(_ token: BackgroundTaskToken)
}

/// `UIApplication`'s background tasks.
@MainActor
final class SystemBackgroundTasks: BackgroundTaskRunning {
    func begin(_ name: String, expired: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken? {
        let identifier = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expired)
        guard identifier != .invalid else { return nil }
        return BackgroundTaskToken(rawValue: identifier.rawValue)
    }

    func end(_ token: BackgroundTaskToken) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token.rawValue))
    }
}
