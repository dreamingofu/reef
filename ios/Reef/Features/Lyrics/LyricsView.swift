import SwiftUI

/// The current track's lyrics. Synced lines follow the playhead (scrolling without animation under Reduce Motion)
/// and a tap on a line seeks there; plain lyrics just scroll. Loading, none, instrumental and errors with Retry.
struct LyricsView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(LyricsModel.self) private var lyrics
    @Environment(ServerSettings.self) private var settings

    var body: some View {
        Group {
            if let track = playback.currentTrack {
                content(lyrics.state(for: track, on: settings.address), track: track)
                    .task(id: LyricsModel.Subject(trackID: track.id, server: settings.address)) {
                        lyrics.load(track, using: settings.api)
                    }
            } else {
                ContentUnavailableView("Nothing Playing", systemImage: "quote.bubble",
                                       description: Text("Lyrics show here while a song plays."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ReefTheme.canvas.ignoresSafeArea())
        .navigationTitle("Lyrics")
    }

    @ViewBuilder
    private func content(_ state: LyricsModel.State, track: Track) -> some View {
        switch state {
        case .idle, .loading:
            ProgressView("Loading lyrics…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("lyrics.loading")
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't Load Lyrics", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") {
                    lyrics.load(track, using: settings.api, force: true)
                }
                .buttonStyle(.reefProminent)
                .accessibilityIdentifier("lyrics.retry")
            }
            .statePage()
        case .loaded(.none):
            ContentUnavailableView("No Lyrics", systemImage: "quote.bubble",
                                   description: Text(track.isPlaceholder
                                                     ? "Lyrics can show once this song is matched."
                                                     : "Reef found no lyrics for this song."))
                .statePage()
                .accessibilityIdentifier("lyrics.none")
        case .loaded(.instrumental):
            ContentUnavailableView("Instrumental", systemImage: "music.note",
                                   description: Text("This song has no words."))
                .statePage()
                .accessibilityIdentifier("lyrics.instrumental")
        case .loaded(.plain(let lines)):
            ScrollView {
                Text(lines.joined(separator: "\n"))
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, ReefTheme.Gap.xl)
                    .padding(.vertical)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("lyrics.plain")
            }
        case .loaded(let synced):
            SyncedLyricsView(lyrics: synced)
        }
    }
}

/// Timed lines with the current one highlighted.
private struct SyncedLyricsView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let lyrics: Lyrics

    var body: some View {
        let lines: [LyricLine] = if case .synced(let lines, _) = lyrics { lines } else { [] }
        let active = lyrics.activeLine(at: playback.elapsed)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: ReefTheme.Gap.xl) {
                    ForEach(lines.indices, id: \.self) { index in
                        line(lines[index], index: index, isActive: index == active)
                            .id(index)
                    }
                }
                .padding(.horizontal, ReefTheme.Gap.xl)
                .padding(.vertical)
            }
            .onChange(of: active, initial: true) { _, active in
                guard let active else { return }
                if reduceMotion {
                    proxy.scrollTo(active, anchor: .center)
                } else {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(active, anchor: .center)
                    }
                }
            }
        }
        .accessibilityIdentifier("lyrics.synced")
    }

    @ViewBuilder
    private func line(_ line: LyricLine, index: Int, isActive: Bool) -> some View {
        let text = Text(line.text.isEmpty ? "♪" : line.text)
            .font(.title2.weight(.bold))
            .foregroundStyle(isActive ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .frame(maxWidth: .infinity, alignment: .leading)
        if playback.canSeek, let time = lyrics.seekTime(ofLine: index) {
            Button {
                playback.seek(to: time)
            } label: {
                text
            }
            .buttonStyle(.plain)
            .accessibilityHint("Plays from this line")
            .accessibilityAddTraits(isActive ? .isSelected : [])
        } else {
            text
                .accessibilityAddTraits(isActive ? .isSelected : [])
        }
    }
}
