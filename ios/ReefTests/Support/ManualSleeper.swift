@testable import Reef

/// A sleeper the test releases by hand. Cancelling the sleeping task ends its wait with `CancellationError`.
@MainActor
final class ManualSleeper: Sleeper {
    private(set) var requested: [Duration] = []
    private(set) var cancelledCount = 0
    private var pending: [Int: CheckedContinuation<Void, any Error>] = [:]
    private var nextID = 0

    var pendingCount: Int { pending.count }

    func sleep(for duration: Duration) async throws {
        requested.append(duration)
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    pending[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.cancel(id)
            }
        }
    }

    /// Ends every pending wait normally.
    func fireAll() {
        let waiting = pending
        pending = [:]
        for continuation in waiting.values {
            continuation.resume()
        }
    }

    private func cancel(_ id: Int) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        cancelledCount += 1
        continuation.resume(throwing: CancellationError())
    }
}
