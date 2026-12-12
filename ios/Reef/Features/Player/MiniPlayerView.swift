import SwiftUI

/// The song that plays, right above the strip on every tab: its cover's colour, two lines, the output picker, Like and
/// Play, and how far it is along the bottom edge. Tapping it opens Now Playing; a swipe sideways changes the song.
/// Nothing at all while nothing is queued.
struct MiniPlayerView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    let openNowPlaying: () -> Void
    @State private var artworkMatch: SpotifyArtworkMatch?
    @State private var tint: ArtworkTint?

    var body: some View {
        if let track = playback.currentTrack {
            HStack(spacing: 0) {
                Button(action: openNowPlaying) {
                    HStack(spacing: 10) {
                        ArtworkView(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.row),
                                    identity: .track(track), cornerRadius: ReefTheme.Radius.thumb,
                                    provenance: $artworkMatch, tint: $tint, upcoming: upcoming)
                            .frame(width: 40, height: 40)
                        details(track)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Now Playing")
                .accessibilityAction(named: "Next") { playback.next() }
                .accessibilityAction(named: "Previous") { playback.previous() }
                .spotifyArtworkAccessibility(artworkMatch)
                .contextMenu {
                    SpotifyArtworkMenuSection(match: artworkMatch)
                }
                AirPlayButton()
                    .frame(width: ReefTheme.minTap, height: ReefTheme.minTap)
                LikeButton(track: track, identifier: "miniPlayer.like")
                PlayPauseButton()
                    .font(.title2)
                    .foregroundStyle(.white)
                    .buttonStyle(.reefIcon)
                    .accessibilityIdentifier("miniPlayer.playPause")
            }
            .padding(.leading, ReefTheme.Gap.sm)
            .padding(.trailing, ReefTheme.Gap.xs)
            .frame(height: 56)
            .background(tint?.color ?? ReefTheme.fill)
            .overlay(alignment: .bottom) {
                MiniProgressLine()
                    .padding(.horizontal, ReefTheme.Gap.sm)
            }
            .clipShape(RoundedRectangle(cornerRadius: ReefTheme.Radius.control, style: .continuous))
            .padding(.horizontal, ReefTheme.Gap.sm)
            .simultaneousGesture(changeSong)
            // The bar keeps its two lines; the player holds the same words at any size.
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
    }

    /// A clear swipe to one side: the next song, or the one before.
    private var changeSong: some Gesture {
        DragGesture(minimumDistance: 30)
            .onEnded { drag in
                guard abs(drag.translation.width) > 70, abs(drag.translation.height) < 40 else { return }
                if drag.translation.width < 0 {
                    if playback.hasNext { playback.next() }
                } else if playback.hasPrevious {
                    playback.previous()
                }
            }
    }

    /// The player's own cover of this song, then the next song's here and there.
    private func upcoming() -> [ArtworkPreload] {
        func player(_ track: Track) -> ArtworkPreload {
            ArtworkPreload(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.header),
                           identity: .track(track), pixels: ArtworkPixels.standard)
        }
        guard let index = playback.currentIndex, let current = playback.currentTrack else { return [] }
        return [player(current)] + playback.queue.following(index, limit: 1).flatMap { next in
            [ArtworkPreload(url: settings.api.artworkURL(for: next.id, size: ArtworkSize.row), identity: .track(next)),
             player(next)]
        }
    }

    private func details(_ track: Track) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(track.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .accessibilityIdentifier("miniPlayer.title")
            HStack(spacing: 4) {
                if artworkMatch != nil {
                    SpotifyGlyph()
                }
                PlaybackCaption(text: track.artist)
                    .accessibilityIdentifier("miniPlayer.status")
            }
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.75))
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Who a song is by, giving way to what the player is doing when that needs saying (loading, retrying, a failure).
/// VoiceOver always hears both.
struct PlaybackCaption: View {
    @Environment(PlaybackController.self) private var playback
    let text: String

    var body: some View {
        let status = playback.status
        Text(isQuiet(status) && !text.isEmpty ? text : status.label)
            .accessibilityLabel(text.isEmpty ? status.label : text)
            .accessibilityValue(status.label)
    }

    private func isQuiet(_ status: PlaybackStatus) -> Bool {
        switch status {
        case .playing, .paused, .idle: true
        case .loading, .buffering, .retrying, .failed: false
        }
    }
}

/// How far into the current track the player is, as a hairline. Decorative: Now Playing has the timeline.
private struct MiniProgressLine: View {
    @Environment(PlaybackController.self) private var playback

    var body: some View {
        GeometryReader { proxy in
            Rectangle()
                .fill(.white.opacity(0.3))
            Rectangle()
                .fill(.white)
                .frame(width: proxy.size.width * fraction)
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }

    private var fraction: CGFloat {
        guard let duration = playback.duration, duration > 0 else { return 0 }
        return CGFloat(min(max(playback.elapsed / duration, 0), 1))
    }
}
