import Foundation
@testable import Reef

/// Records what the controller asks for; the test decides which media events happen.
@MainActor
final class FakeMediaEngine: MediaEngine {
    var onEvent: ((MediaLoadID, MediaEvent) -> Void)?
    private(set) var loads: [(url: URL, id: MediaLoadID)] = []
    private(set) var playCount = 0
    private(set) var pauseCount = 0
    private(set) var seeks: [Double] = []
    private(set) var stopCount = 0

    var lastID: MediaLoadID? { loads.last?.id }
    var lastURL: URL? { loads.last?.url }

    func load(_ url: URL, id: MediaLoadID) {
        loads.append((url, id))
    }

    func play() {
        playCount += 1
    }

    func pause() {
        pauseCount += 1
    }

    func seek(to seconds: Double) {
        seeks.append(seconds)
    }

    func stop() {
        stopCount += 1
    }

    /// Sends `event` as if it came from load `id` (default: the latest).
    func emit(_ event: MediaEvent, id: MediaLoadID? = nil) {
        guard let id = id ?? lastID else { return }
        onEvent?(id, event)
    }
}
