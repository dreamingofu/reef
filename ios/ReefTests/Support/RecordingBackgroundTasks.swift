@testable import Reef

/// Background time the test grants, expires and inspects: every stretch begun and every token ended, in order.
@MainActor
final class RecordingBackgroundTasks: BackgroundTaskRunning {
    /// Whether the system grants time at all.
    var grants = true
    /// The time runs out while it is being granted (before `begin` returns).
    var expiresWhileBeginning = false
    private(set) var begun: [BackgroundTaskToken] = []
    private(set) var ended: [BackgroundTaskToken] = []
    private var expirations: [BackgroundTaskToken: @MainActor @Sendable () -> Void] = [:]

    /// Stretches begun and not yet ended.
    var open: [BackgroundTaskToken] { begun.filter { !ended.contains($0) } }

    func begin(_ name: String, expired: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken? {
        guard grants else { return nil }
        let token = BackgroundTaskToken(rawValue: begun.count + 1)
        begun.append(token)
        expirations[token] = expired
        if expiresWhileBeginning {
            expired()
        }
        return token
    }

    func end(_ token: BackgroundTaskToken) {
        ended.append(token)
    }

    /// The system says `token`'s time is up.
    func expire(_ token: BackgroundTaskToken) {
        expirations[token]?()
    }
}
