@testable import Reef

@MainActor
final class RecordingNowPlaying: NowPlayingPublishing {
    private(set) var snapshots: [NowPlayingSnapshot?] = []

    var latest: NowPlayingSnapshot? { snapshots.last ?? nil }

    func publish(_ snapshot: NowPlayingSnapshot?) {
        snapshots.append(snapshot)
    }
}
