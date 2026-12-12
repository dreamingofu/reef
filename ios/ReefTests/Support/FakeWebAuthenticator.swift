import Foundation
@testable import Reef

/// Stands in for the system verification sheet: records the pages it was asked to open (never opens one) and
/// answers when the test says so. A page the app cancels just stays unanswered.
@MainActor
final class FakeWebAuthenticator: WebAuthenticating {
    private(set) var opened: [URL] = []
    private var waiting: [CheckedContinuation<WebAuthenticationOutcome, Never>] = []

    var waitingCount: Int { waiting.count }

    func authenticate(_ url: URL) async -> WebAuthenticationOutcome {
        opened.append(url)
        return await withCheckedContinuation { waiting.append($0) }
    }

    /// Answers the oldest open page.
    func finish(_ outcome: WebAuthenticationOutcome) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().resume(returning: outcome)
    }
}

/// A server address and a clock the tests move.
@MainActor
final class MutableEnvironment {
    var server: ServerAddress
    var now = Date(timeIntervalSince1970: 1_792_672_496)

    init(server: ServerAddress) {
        self.server = server
    }
}

/// Polls (real time, bounded) until `condition` holds, letting main-actor tasks and transport answers run.
@MainActor
func eventually(_ condition: () -> Bool, timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}
