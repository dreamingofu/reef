import AVKit
import SwiftUI

/// The full player sheet. It only reads the app's `PlaybackController`; dismissing it never affects playback.
/// Queue and lyrics open inside the sheet's own navigation stack.
struct NowPlayingView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @Environment(SourceCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The Spotify match the cover shows, while it does.
    @State private var artworkMatch: SpotifyArtworkMatch?
    /// How tall the page and everything under the cover are: the cover takes what is left. The first guess is a
    /// one-line title on a standard iPhone.
    @State private var pageHeight: CGFloat = 700
    @State private var controlsHeight: CGFloat = 320

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: ReefTheme.Gap.lg) {
                    PlayerArtwork(url: artworkURL, identity: playback.currentTrack.flatMap(ArtworkIdentity.track),
                                  height: artworkHeight, match: $artworkMatch)
                    VStack(spacing: ReefTheme.Gap.lg) {
                        if let artworkMatch {
                            SpotifyArtworkLink(match: artworkMatch)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, -ReefTheme.Gap.lg)
                        }
                        details
                        PlaybackTimeline()
                        TransportControls()
                        PlayerFooter()
                    }
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { controlsHeight = $0 }
                }
                .padding(.horizontal, ReefTheme.Gap.xl)
                .padding(.vertical, ReefTheme.Gap.sm)
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { pageHeight = $0 }
            .scrollBounceBehavior(.basedOnSize)
            .background(ReefTheme.canvas.ignoresSafeArea())
            .navigationTitle("Now Playing")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: PlayerPage.self) { page in
                switch page {
                case .queue: QueueView()
                case .lyrics: LyricsView()
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done", systemImage: "chevron.down", action: close)
                        .labelStyle(.iconOnly)
                        .tint(.primary)
                }
            }
        }
    }

    /// As tall as leaves the timeline, the transport, Lyrics and Queue on the first screen whatever the title's
    /// length, up to a bit under half the page; past a small cover the page scrolls instead.
    private var artworkHeight: CGFloat {
        guard !typeSize.isAccessibilitySize, playback.currentTrack != nil else { return pageHeight * 0.3 }
        let left = pageHeight - controlsHeight - ReefTheme.Gap.lg - 2 * ReefTheme.Gap.sm
        return min(max(left, 160), pageHeight * 0.46)
    }

    private var artworkURL: URL? {
        playback.currentTrack.flatMap { settings.api.artworkURL(for: $0.id, size: ArtworkSize.header) }
    }

    /// The song with its save controls beside it (under it at accessibility text sizes). Nothing is cut: long
    /// titles wrap.
    private var details: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReefTheme.Gap.sm))
            : AnyLayout(HStackLayout(alignment: .top, spacing: ReefTheme.Gap.sm))
        return layout {
            VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
                Text(playback.currentTrack.map { $0.title.isEmpty ? "Untitled" : $0.title } ?? "Not playing")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("nowPlaying.title")
                if let track = playback.currentTrack {
                    let credit = [track.artist, track.album ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !credit.isEmpty {
                        Text(credit)
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    status(track)
                } else {
                    Text("Pick a song in Home, Search or Library.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let track = playback.currentTrack {
                HStack(spacing: 0) {
                    LikeButton(track: track)
                    PlayerDownloadButton(track: track)
                }
                .foregroundStyle(.primary)
                // The glyph, not its 44 pt frame, lines up with the cover's edge.
                .padding(.trailing, typeSize.isAccessibilitySize ? 0 : -10)
                .padding(.top, typeSize.isAccessibilitySize ? 0 : -6)
            }
        }
    }

    /// What the player is doing, then why it failed or whose audio it is.
    private func status(_ track: Track) -> some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
            Text(playback.status.label)
                .accessibilityIdentifier("nowPlaying.status")
            if case .failed(let message) = playback.status {
                Text(message)
                    .accessibilityIdentifier("nowPlaying.message")
            } else if playback.isStreamingLibraryCopy {
                Label("From your library", systemImage: "externaldrive")
            } else if let source = catalog.matchedAudioSource(track, on: settings.address) {
                // A catalog song plays a matched YouTube / Monochrome recording, never the service's own audio.
                Label("\(source) · Matched audio", systemImage: "link")
                    .accessibilityIdentifier("nowPlaying.matchedAudio")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    private func close() {
        dismiss()
    }
}

/// Pages pushed inside the Now Playing sheet.
enum PlayerPage: Hashable {
    case queue
    case lyrics
}

/// The whole cover on the charcoal page, as tall as the page leaves it (`NowPlayingView.artworkHeight`). It settles back a little while paused, unless
/// Reduce Motion is on. Nothing is drawn on it and none of its colour reaches the controls. Decorative.
private struct PlayerArtwork: View {
    let url: URL?
    let identity: ArtworkIdentity?
    let height: CGFloat
    @Binding var match: SpotifyArtworkMatch?
    @Environment(PlaybackController.self) private var playback
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rests = !reduceMotion && !playback.wantsToPlay
        ArtworkView(url: url, identity: identity, cornerRadius: ReefTheme.Radius.cover, provenance: $match)
            .scaleEffect(rests ? 0.94 : 1)
            .animation(.smooth(duration: 0.35), value: rests)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .accessibilityHidden(true)
    }
}

/// Shuffle, Previous, the big red Play / Pause, Next and Repeat. At accessibility text sizes the three transport
/// buttons keep their row and Shuffle and Repeat move under them with their names.
struct TransportControls: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: ReefTheme.Gap.lg) {
                transport
                    .frame(maxWidth: .infinity)
                shuffleButton
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.bordered)
                repeatButton
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.bordered)
            }
        } else {
            HStack {
                shuffleButton
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .buttonStyle(.reefIcon)
                    .background(playback.isShuffled ? ReefTheme.fill : .clear, in: Circle())
                Spacer(minLength: 0)
                transport
                Spacer(minLength: 0)
                repeatButton
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .buttonStyle(.reefIcon)
                    .background(playback.repeatMode == .off ? .clear : ReefTheme.fill, in: Circle())
            }
        }
    }

    private var transport: some View {
        HStack(spacing: ReefTheme.Gap.md) {
            Button("Previous", systemImage: "backward.fill", action: playback.previous)
                .labelStyle(.iconOnly)
                .font(.title)
                .buttonStyle(.reefIcon(width: 60, height: 60))
                .disabled(!playback.hasPrevious)
            PlayPauseButton()
                .font(.title.weight(.semibold))
                .foregroundStyle(.white)
                .buttonStyle(.reefIcon(width: 72, height: 72))
                .background(playback.currentTrack == nil ? ReefTheme.fill : ReefTheme.accent, in: Circle())
                .accessibilityIdentifier("nowPlaying.playPause")
            Button("Next", systemImage: "forward.fill", action: playback.next)
                .labelStyle(.iconOnly)
                .font(.title)
                .buttonStyle(.reefIcon(width: 60, height: 60))
                .disabled(!playback.hasNext)
                .accessibilityIdentifier("nowPlaying.next")
        }
        .foregroundStyle(.primary)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var shuffleButton: some View {
        Button("Shuffle", systemImage: "shuffle") {
            playback.setShuffle(!playback.isShuffled)
        }
        .tint(playback.isShuffled ? ReefTheme.accent : .secondary)
        .foregroundStyle(playback.isShuffled ? ReefTheme.accent : .secondary)
        .accessibilityValue(playback.isShuffled ? "On" : "Off")
        .accessibilityIdentifier("nowPlaying.shuffle")
    }

    private var repeatButton: some View {
        Button("Repeat", systemImage: playback.repeatMode == .one ? "repeat.1" : "repeat") {
            playback.cycleRepeatMode()
        }
        .tint(playback.repeatMode == .off ? .secondary : ReefTheme.accent)
        .foregroundStyle(playback.repeatMode == .off ? .secondary : ReefTheme.accent)
        .accessibilityValue(repeatValue)
        .accessibilityIdentifier("nowPlaying.repeat")
    }

    private var repeatValue: String {
        switch playback.repeatMode {
        case .off: "Off"
        case .all: "All"
        case .one: "One"
        }
    }
}

/// Lyrics and Queue by name, then the system's AirPlay output picker. Stacked at accessibility text sizes.
private struct PlayerFooter: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReefTheme.Gap.sm))
            : AnyLayout(HStackLayout(spacing: ReefTheme.Gap.sm))
        layout {
            page(.lyrics, "Lyrics", systemImage: "quote.bubble")
                .disabled(playback.currentTrack == nil)
                .accessibilityIdentifier("nowPlaying.lyrics")
            page(.queue, "Queue", systemImage: "list.bullet")
                .accessibilityIdentifier("nowPlaying.queue")
            AirPlayButton()
                .frame(width: ReefTheme.minTap, height: ReefTheme.minTap)
                .reefSurface(radius: ReefTheme.Radius.control)
                .accessibilityIdentifier("nowPlaying.airPlay")
        }
    }

    private func page(_ page: PlayerPage, _ title: String, systemImage: String) -> some View {
        NavigationLink(value: page) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(FilledButtonStyle(color: ReefTheme.surface))
        .controlSize(.small)
    }
}

/// The system AirPlay / output route picker (AVKit's own control).
private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = .label
        picker.activeTintColor = UIColor(ReefTheme.accent)
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Likes / unlikes on the server; shows what the server last said.
struct LikeButton: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    let track: Track

    var body: some View {
        let liked = library.isLiked(track, on: settings.address)
        Button(liked ? "Unlike" : "Like", systemImage: liked ? "heart.fill" : "heart") {
            let api = settings.api
            Task { await library.setLiked(!liked, track, using: api) }
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .foregroundStyle(liked ? ReefTheme.accent : .primary)
        .buttonStyle(.reefIcon)
        .disabled(track.isPlaceholder || library.pendingLikes.contains(track.id))
        .accessibilityIdentifier("nowPlaying.like")
    }
}
