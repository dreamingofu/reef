import SwiftUI

/// Elapsed / remaining time and a seek slider. Dragging doesn't seek until the finger lifts.
struct PlaybackTimeline: View {
    @Environment(PlaybackController.self) private var playback
    @State private var position: Double = 0
    @State private var isScrubbing = false

    var body: some View {
        let duration = playback.duration ?? 0
        VStack(spacing: 0) {
            Slider(value: $position, in: 0...max(duration, 1), onEditingChanged: scrubbingChanged)
                .tint(ReefTheme.accent)
                .disabled(playback.duration == nil)
                .accessibilityLabel("Position")
            HStack {
                Text(Duration.seconds(position), format: .time(pattern: .minuteSecond))
                Spacer()
                Text("-\(Duration.seconds(max(duration - position, 0)).formatted(.time(pattern: .minuteSecond)))")
                    .accessibilityLabel("\(Duration.seconds(max(duration - position, 0)).formatted(.time(pattern: .minuteSecond))) left")
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .onChange(of: playback.elapsed, initial: true) { _, elapsed in
            if !isScrubbing {
                position = elapsed
            }
        }
    }

    private func scrubbingChanged(_ editing: Bool) {
        isScrubbing = editing
        if !editing {
            playback.seek(to: position)
        }
    }
}
