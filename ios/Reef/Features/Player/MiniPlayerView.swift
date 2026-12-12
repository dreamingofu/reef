import SwiftUI

/// The tab bar accessory: a progress hairline over what's playing, Play / Pause and Next, on a matte surface so no
/// cover behind it tints the controls. Tapping the title opens Now Playing. With nothing queued it is one quiet line.
struct MiniPlayerView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @ScaledMetric(relativeTo: .subheadline) private var artSide: CGFloat = 36
    let openNowPlaying: () -> Void
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        HStack(spacing: 0) {
            if let track = playback.currentTrack {
                Button(action: openNowPlaying) {
                    HStack(spacing: ReefTheme.Gap.md) {
                        ArtworkView(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.row),
                                    identity: .track(track), cornerRadius: ReefTheme.Radius.thumb,
                                    provenance: $artworkMatch, upcoming: upcoming)
                            .frame(width: min(artSide, 40), height: min(artSide, 40))
                        details(track)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Now Playing")
                .spotifyArtworkAccessibility(artworkMatch)
                .contextMenu {
                    SpotifyArtworkMenuSection(match: artworkMatch)
                }
            } else {
                Text("Not playing")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("miniPlayer.title")
            }
            PlayPauseButton()
                .font(.title3)
                .foregroundStyle(ReefTheme.accent)
                .buttonStyle(.reefIcon)
                .accessibilityIdentifier("miniPlayer.playPause")
            if playback.currentTrack != nil {
                Button("Next", systemImage: "forward.fill", action: playback.next)
                    .labelStyle(.iconOnly)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .buttonStyle(.reefIcon)
                    .disabled(!playback.hasNext)
            }
        }
        .padding(.leading, ReefTheme.Gap.lg)
        .padding(.trailing, ReefTheme.Gap.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ReefTheme.surface)
        .overlay(alignment: .top) {
            if playback.currentTrack != nil {
                MiniProgressLine()
                    .padding(.horizontal, 22)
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
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("miniPlayer.title")
            HStack(spacing: 4) {
                if artworkMatch != nil {
                    SpotifyGlyph()
                }
                if !track.artist.isEmpty {
                    Text(track.artist)
                    Text("·")
                        .accessibilityHidden(true)
                }
                Text(playback.status.label)
                    .layoutPriority(1)
                    .accessibilityIdentifier("miniPlayer.status")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// How far into the current track the player is, as a red hairline. Decorative: Now Playing has the timeline.
private struct MiniProgressLine: View {
    @Environment(PlaybackController.self) private var playback

    var body: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(ReefTheme.outline)
            Capsule()
                .fill(ReefTheme.accent)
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
