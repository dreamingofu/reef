import SwiftUI

/// A finger on the timeline: where it points, for the one queue entry it came down on. Once another entry plays it
/// means nothing, not even if that first one comes back.
struct TimelineScrub: Equatable {
    private(set) var seconds: Double
    private var entry: QueueEntry.ID?

    init(entry: QueueEntry.ID?, seconds: Double) {
        self.entry = entry
        self.seconds = seconds
    }

    mutating func move(to seconds: Double) {
        self.seconds = seconds
    }

    /// Another entry plays now.
    mutating func entryDidChange(to current: QueueEntry.ID?) {
        if entry != current { entry = nil }
    }

    /// Where the finger points, while `current` is still the entry it came down on.
    func target(in current: QueueEntry.ID?) -> Double? {
        entry != nil && entry == current ? seconds : nil
    }
}

/// A slim line with a small dot for where the song is, and elapsed / remaining time under it. Dragging doesn't seek
/// until the finger lifts; a drag the system takes away (the app is left with the finger down) or that another
/// song overtakes never does. To assistive technologies it is a slider.
struct PlaybackTimeline: View {
    @Environment(PlaybackController.self) private var playback
    @State private var scrub: TimelineScrub?
    /// Falls back to false however the touch ends, a cancelled one too (which `onEnded` never hears of).
    @GestureState private var isTouched = false

    /// Where the finger points, while it does.
    private var target: Double? { scrub?.target(in: playback.currentEntry?.id) }
    private var position: Double { target ?? playback.elapsed }

    var body: some View {
        let duration = playback.duration ?? 0
        let remaining = Duration.seconds(max(duration - position, 0)).formatted(.time(pattern: .minuteSecond))
        VStack(spacing: -6) {
            line(duration)
            HStack {
                Text(Duration.seconds(position), format: .time(pattern: .minuteSecond))
                Spacer()
                Text("-\(remaining)")
                    .accessibilityLabel("\(remaining) left")
            }
            .font(.caption2)
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.75))
        }
        .onChange(of: isTouched) { _, isTouched in
            if !isTouched { scrub = nil }
        }
        .onChange(of: playback.currentEntry?.id) { _, entry in
            scrub?.entryDidChange(to: entry)
        }
    }

    private func line(_ duration: Double) -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let fraction = duration > 0 ? min(max(position / duration, 0), 1) : 0
            let dot: CGFloat = target != nil ? 18 : 12
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.3))
                    .frame(height: 4)
                Capsule()
                    .fill(.white)
                    .frame(width: width * fraction, height: 4)
                Circle()
                    .fill(.white)
                    .frame(width: dot, height: dot)
                    .offset(x: min(max(width * fraction - dot / 2, 0), width - dot))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isTouched) { _, isTouched, _ in isTouched = true }
                    .onChanged { drag in
                        guard duration > 0, width > 0 else { return }
                        let seconds = duration * min(max(drag.location.x / width, 0), 1)
                        if scrub == nil {
                            scrub = TimelineScrub(entry: playback.currentEntry?.id, seconds: seconds)
                        } else {
                            scrub?.move(to: seconds)
                        }
                    }
                    .onEnded { _ in
                        if let target { playback.seek(to: target) }
                        scrub = nil
                    }
            )
        }
        .frame(height: ReefTheme.minTap)
        .opacity(playback.duration == nil ? 0.5 : 1)
        .accessibilityRepresentation {
            Slider(value: Binding(get: { position }, set: { playback.seek(to: $0) }), in: 0...max(duration, 1), step: 5)
                .disabled(playback.duration == nil)
                .accessibilityLabel("Position")
                .accessibilityValue(Duration.seconds(position).formatted(.time(pattern: .minuteSecond)))
        }
    }
}

/// The white disc that plays and pauses, in the player and under the lyrics.
struct PlayDisc: View {
    var side: CGFloat = 64
    var identifier = "nowPlaying.playPause"

    var body: some View {
        PlayPauseButton()
            .font(.system(size: side * 0.42, weight: .bold))
            .buttonStyle(DiscButtonStyle(side: side))
            .accessibilityIdentifier(identifier)
    }
}

/// A white disc with a black glyph; a small one keeps a 44 pt target around it.
private struct DiscButtonStyle: ButtonStyle {
    let side: CGFloat
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.black)
            .frame(width: side, height: side)
            .background(.white.opacity(isEnabled ? 1 : 0.4), in: Circle())
            .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
