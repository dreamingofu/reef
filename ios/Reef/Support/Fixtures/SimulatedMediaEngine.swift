#if DEBUG
import Foundation

/// A silent engine for the UI smoke test: every stream is ready right away and "plays" without audio. Time stands
/// still, unless songs are given a length: then it passes while one plays, and the song ends.
@MainActor
final class SimulatedMediaEngine: MediaEngine {
    var onEvent: ((MediaLoadID, MediaEvent) -> Void)?
    private var currentID: MediaLoadID?
    private let songSeconds: Double?
    private var position: Double = 0
    private var clock: Task<Void, Never>?

    init(songSeconds: Double? = nil) {
        self.songSeconds = songSeconds
    }

    func load(_ url: URL, id: MediaLoadID) {
        clock?.cancel()
        position = 0
        currentID = id
        send(.ready(duration: songSeconds ?? 180), id: id)
    }

    func play() {
        guard let currentID else { return }
        send(.playing, id: currentID)
        runClock(for: currentID)
    }

    func pause() {
        clock?.cancel()
    }

    func seek(to seconds: Double) {
        guard let currentID else { return }
        position = seconds
        send(.progress(seconds), id: currentID)
        send(.seekCompleted, id: currentID)
    }

    func stop() {
        clock?.cancel()
        currentID = nil
    }

    private func runClock(for id: MediaLoadID) {
        guard let songSeconds else { return }
        clock?.cancel()
        clock = Task { [weak self] in
            while (try? await Task.sleep(for: .milliseconds(250))) != nil {
                guard let self, self.currentID == id else { return }
                self.position += 0.25
                guard self.position < songSeconds else {
                    self.onEvent?(id, .ended)
                    return
                }
                self.onEvent?(id, .progress(self.position))
            }
        }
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
