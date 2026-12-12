import SwiftUI

struct PlayPauseButton: View {
    @Environment(PlaybackController.self) private var playback

    var body: some View {
        Button(
            playback.wantsToPlay ? "Pause" : "Play",
            systemImage: playback.wantsToPlay ? "pause.fill" : "play.fill",
            action: playback.togglePlayPause
        )
        .labelStyle(.iconOnly)
        .contentTransition(.symbolEffect(.replace))
        .disabled(playback.currentTrack == nil)
    }
}
