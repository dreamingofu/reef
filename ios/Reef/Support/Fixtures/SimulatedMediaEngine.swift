#if DEBUG
import Foundation

/// A silent engine for the UI smoke test: every stream is ready right away and "plays" without audio.
@MainActor
final class SimulatedMediaEngine: MediaEngine {
    var onEvent: ((MediaLoadID, MediaEvent) -> Void)?
    private var currentID: MediaLoadID?

    func load(_ url: URL, id: MediaLoadID) {
        currentID = id
        send(.ready(duration: 180), id: id)
    }

    func play() {
        guard let currentID else { return }
        send(.playing, id: currentID)
    }

    func pause() {}

    func seek(to seconds: Double) {
        guard let currentID else { return }
        send(.progress(seconds), id: currentID)
        send(.seekCompleted, id: currentID)
    }

    func stop() {
        currentID = nil
    }

    /// Delivered on the next main-actor turn, like real media callbacks.
    private func send(_ event: MediaEvent, id: MediaLoadID) {
        Task { [weak self] in
            guard let self, self.currentID == id else { return }
            self.onEvent?(id, event)
        }
    }
}
#endif
