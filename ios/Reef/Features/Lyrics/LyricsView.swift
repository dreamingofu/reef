import SwiftUI

/// The current track's lyrics, as a sheet in the cover's colour over the player, with the timeline and Play always at
/// its foot. Synced lines follow the playhead (scrolling without animation under Reduce Motion) until the listener drags
/// them away, and again after Follow Lyrics; a tap on a line seeks there; plain lyrics just scroll. Loading, none,
/// instrumental and errors with Retry.
struct LyricsView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(LyricsModel.self) private var lyrics
    @Environment(ServerSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    let tint: ArtworkTint?

    var body: some View {
        VStack(spacing: 0) {
            header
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
            VStack(spacing: ReefTheme.Gap.sm) {
                PlaybackTimeline()
                PlayDisc(identifier: "lyrics.playPause")
            }
            .padding(.horizontal, ReefTheme.Gap.xl)
            .padding(.bottom, ReefTheme.Gap.md)
        }
        .foregroundStyle(.white)
        .presentationBackground {
            tint?.lifted ?? ReefTheme.fill
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Button("Close Lyrics", systemImage: "chevron.down") { dismiss() }
                .labelStyle(.iconOnly)
                .font(.body.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(.black.opacity(0.35), in: Circle())
                .buttonStyle(.reefIcon)
                .accessibilityIdentifier("lyrics.close")
            VStack(spacing: 1) {
                Text(playback.currentTrack?.title ?? "Lyrics")
                    .font(.footnote.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("lyrics.title")
                if let artist = playback.currentTrack?.artist, !artist.isEmpty {
                    Text(artist)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            Color.clear.frame(width: ReefTheme.minTap, height: ReefTheme.minTap)
        }
        .padding(.horizontal, ReefTheme.Gap.md)
        .padding(.top, ReefTheme.Gap.md)
        .padding(.bottom, ReefTheme.Gap.xs)
        .contentShape(Rectangle())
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
                    .font(.title2.bold())
                    .lineSpacing(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, ReefTheme.Gap.xl)
                    .padding(.vertical)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("lyrics.plain")
            }
            .lyricsEdges()
        case .loaded(let synced):
            // Another song's (or server's) lyrics start over, following.
            SyncedLyricsView(lyrics: synced)
                .id(LyricsModel.Subject(trackID: track.id, server: settings.address))
        }
    }
}

private extension View {
    /// Lines fade out at the top and bottom of the page instead of being cut.
    func lyricsEdges() -> some View {
        mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 24)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 40)
            }
        }
    }
}

/// Timed lines with the current one highlighted. They keep it centred until a drag: then they stay where they were
/// put, with Follow Lyrics to go back to the line being sung (which never moves the playback).
private struct SyncedLyricsView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let lyrics: Lyrics
    @State private var follows = true

    var body: some View {
        let lines: [LyricLine] = if case .synced(let lines, _) = lyrics { lines } else { [] }
        let active = lyrics.activeLine(at: playback.elapsed)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.indices, id: \.self) { index in
                        line(lines[index], index: index, isActive: index == active)
                            .id(index)
                    }
                }
                .padding(.horizontal, ReefTheme.Gap.xl)
                .padding(.vertical)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .lyricsEdges()
            // Here, not around the whole view: there it would name Follow Lyrics too.
            .accessibilityIdentifier("lyrics.synced")
            // Only a finger that drags counts: a tap on a line never gets this far, and the view's own scrolling is
            // `animating`.
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { follows = false }
            }
            .onChange(of: active, initial: true) { _, active in
                guard follows, let active else { return }
                scroll(proxy, to: active)
            }
            .overlay(alignment: .bottom) {
                if !follows {
                    Button("Follow Lyrics", systemImage: "arrow.up.and.down.text.horizontal") {
                        follows = true
                        // Before the first line is sung there is none to go to: the top.
                        scroll(proxy, to: active ?? 0)
                    }
                    .buttonStyle(WhitePillButtonStyle())
                    .accessibilityHint("Goes back to the line being sung")
                    .accessibilityIdentifier("lyrics.follow")
                    .padding(.vertical, ReefTheme.Gap.sm)
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: follows)
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to line: Int) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
            proxy.scrollTo(line, anchor: .center)
        }
    }

    @ViewBuilder
    private func line(_ line: LyricLine, index: Int, isActive: Bool) -> some View {
        let text = Text(line.text.isEmpty ? "♪" : line.text)
            .font(.title2.weight(.bold))
            .foregroundStyle(.white.opacity(isActive ? 1 : 0.6))
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: ReefTheme.minTap, alignment: .leading)
            .contentShape(Rectangle())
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
