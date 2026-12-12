import SwiftUI

/// The tab bar accessory: a progress hairline over what's playing, Play / Pause and Next. Tapping the title opens
/// Now Playing.
struct MiniPlayerView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @ScaledMetric(relativeTo: .subheadline) private var artSide: CGFloat = 36
    let openNowPlaying: () -> Void
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        HStack(spacing: ReefTheme.Gap.md) {
            ArtworkView(url: playback.currentTrack.flatMap { settings.api.artworkURL(for: $0.id, size: ArtworkSize.row) },
                        identity: playback.currentTrack.flatMap(ArtworkIdentity.track),
                        cornerRadius: ReefTheme.Radius.thumb, provenance: $artworkMatch)
                .frame(width: min(artSide, 48), height: min(artSide, 48))
            Button(action: openNowPlaying) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(playback.currentTrack?.title ?? "Not playing")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("miniPlayer.title")
                    HStack(spacing: 4) {
                        if artworkMatch != nil {
                            SpotifyGlyph()
                        }
                        if let artist = playback.currentTrack?.artist, !artist.isEmpty {
                            Text(artist)
                            Text("·")
                                .accessibilityHidden(true)
                        }
                        Text(playback.status.label)
                            .accessibilityIdentifier("miniPlayer.status")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(playback.currentTrack == nil)
            .spotifyArtworkAccessibility(artworkMatch)
            .contextMenu {
                SpotifyArtworkMenuSection(match: artworkMatch)
            }
            PlayPauseButton()
                .font(.title3)
                .foregroundStyle(ReefTheme.accent)
                .buttonStyle(.reefIcon)
                .accessibilityIdentifier("miniPlayer.playPause")
            Button("Next", systemImage: "forward.fill", action: playback.next)
                .labelStyle(.iconOnly)
                .font(.title3)
                .foregroundStyle(ReefTheme.accent)
                .buttonStyle(.reefIcon)
                .disabled(!playback.hasNext)
        }
        .padding(.horizontal, ReefTheme.Gap.lg)
        .overlay(alignment: .top) {
            MiniProgressLine()
                .padding(.horizontal, 22)
        }
    }
}

/// How far into the current track the player is, as a red hairline. Decorative: Now Playing has the timeline.
private struct MiniProgressLine: View {
    @Environment(PlaybackController.self) private var playback

    var body: some View {
        GeometryReader { proxy in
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
