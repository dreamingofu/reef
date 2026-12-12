@testable import Reef

@MainActor
final class FakeAudioSession: AudioSessionControlling {
    struct Refused: Error {}

    private(set) var activations = 0
    /// While true, activation throws (the system still holds the session, e.g. during a call).
    var refusesActivation = false

    func activate() throws {
        activations += 1
        if refusesActivation {
            throw Refused()
        }
    }
}
