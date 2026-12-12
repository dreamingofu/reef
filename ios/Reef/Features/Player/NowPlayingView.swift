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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: ReefTheme.Gap.xl) {
                    PlayerHero(url: artworkURL, identity: playback.currentTrack.flatMap(ArtworkIdentity.track),
                               match: $artworkMatch)
                    VStack(spacing: ReefTheme.Gap.xl) {
                        if let artworkMatch {
                            SpotifyArtworkLink(match: artworkMatch)
                                .padding(.bottom, -ReefTheme.Gap.lg)
                        }
                        details
                        PlaybackTimeline()
                        TransportControls()
                        PlayerFooter()
                    }
                    .padding(.horizontal, ReefTheme.Gap.xl)
                    // The title sits on the cover's faded lower edge; Spotify art is shown whole, nothing on it.
                    .padding(.top, typeSize.isAccessibilitySize || artworkMatch != nil ? 0 : -56)
                }
                .padding(.bottom, ReefTheme.Gap.xl)
            }
            .ignoresSafeArea(edges: .top)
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
                }
                ToolbarItem(placement: .principal) {
                    // Over the cover: a glass capsule keeps the title readable on any art.
                    Text("Now Playing")
                        .font(.headline)
                        .padding(.horizontal, ReefTheme.Gap.md)
                        .padding(.vertical, 6)
                        .glassEffect(.regular, in: .capsule)
                        .accessibilityAddTraits(.isHeader)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: PlayerPage.queue) {
                        Label("Queue", systemImage: "list.bullet")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityIdentifier("nowPlaying.queue")
                }
            }
        }
    }

    private var artworkURL: URL? {
        playback.currentTrack.flatMap { settings.api.artworkURL(for: $0.id, size: ArtworkSize.header) }
    }

    /// Title, artist and what's playing, centred under the cover. Nothing is cut: long titles wrap.
    @ViewBuilder
    private var details: some View {
        VStack(spacing: ReefTheme.Gap.xs) {
            Text(playback.currentTrack.map { $0.title.isEmpty ? "Untitled" : $0.title } ?? "Not playing")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("nowPlaying.title")
            if let artist = playback.currentTrack?.artist, !artist.isEmpty {
                Text(artist)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            if let album = playback.currentTrack?.album {
                Text(album)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(playback.status.label)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("nowPlaying.status")
            if case .failed(let message) = playback.status {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("nowPlaying.message")
            } else if playback.isStreamingLibraryCopy {
                Label("From your library", systemImage: "externaldrive")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if let track = playback.currentTrack,
                      let source = catalog.matchedAudioSource(track, on: settings.address) {
                // A catalog song plays a matched YouTube / Monochrome recording, never the service's own audio.
                Label("\(source) · Matched audio", systemImage: "link")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("nowPlaying.matchedAudio")
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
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

/// The cover edge to edge at the top of the player, under the bar's buttons, fading into the grey page at its
/// lower edge. At accessibility text sizes it is a shorter band, leaving room for the text. Decorative.
/// Spotify art is never faded or written on: while it shows (`match`), the fade goes.
private struct PlayerHero: View {
    let url: URL?
    let identity: ArtworkIdentity?
    @Binding var match: SpotifyArtworkMatch?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ArtworkView(url: url, identity: identity, cornerRadius: 0, provenance: $match)
            .frame(maxWidth: .infinity)
            .frame(height: typeSize.isAccessibilitySize ? 260 : nil, alignment: .center)
            .clipped()
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [ReefTheme.canvas.opacity(0), ReefTheme.canvas],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 140)
                    .opacity(match == nil ? 1 : 0)
            }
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
                    .font(.title3)
                    .buttonStyle(.reefIcon)
                Spacer(minLength: 0)
                transport
                Spacer(minLength: 0)
                repeatButton
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .buttonStyle(.reefIcon)
            }
        }
    }

    private var transport: some View {
        HStack(spacing: ReefTheme.Gap.md) {
            Button("Previous", systemImage: "backward.fill", action: playback.previous)
                .labelStyle(.iconOnly)
                .font(.title2)
                .buttonStyle(.reefIcon(width: 60, height: 60))
                .background(ReefTheme.surface,
                            in: RoundedRectangle(cornerRadius: ReefTheme.Radius.card, style: .continuous))
                .disabled(!playback.hasPrevious)
            PlayPauseButton()
                .font(.title.weight(.semibold))
                .foregroundStyle(.white)
                .buttonStyle(.reefIcon(width: 104, height: 64))
                .background(ReefTheme.accent.opacity(playback.currentTrack == nil ? 0.4 : 1), in: Capsule())
                .accessibilityIdentifier("nowPlaying.playPause")
            Button("Next", systemImage: "forward.fill", action: playback.next)
                .labelStyle(.iconOnly)
                .font(.title2)
                .buttonStyle(.reefIcon(width: 60, height: 60))
                .background(ReefTheme.surface,
                            in: RoundedRectangle(cornerRadius: ReefTheme.Radius.card, style: .continuous))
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

/// Lyrics on the left, Like in the middle, the system's AirPlay output picker on the right.
private struct PlayerFooter: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack {
            NavigationLink(value: PlayerPage.lyrics) {
                Label("Lyrics", systemImage: "quote.bubble")
                    .labelStyle(.adaptiveIconOnly(typeSize.isAccessibilitySize))
                    .font(.title3)
                    .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                    .contentShape(Rectangle())
            }
            .disabled(playback.currentTrack == nil)
            .accessibilityIdentifier("nowPlaying.lyrics")
            Spacer()
            if let track = playback.currentTrack {
                LikeButton(track: track)
                PlayerDownloadButton(track: track)
            }
            Spacer()
            AirPlayButton()
                .frame(width: ReefTheme.minTap, height: ReefTheme.minTap)
                .accessibilityIdentifier("nowPlaying.airPlay")
        }
        .foregroundStyle(.secondary)
    }
}

/// The system AirPlay / output route picker (AVKit's own control).
private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = .secondaryLabel
        picker.activeTintColor = UIColor(ReefTheme.accent)
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Icons only, unless text is at accessibility sizes (the stacked layout has room for the titles there).
struct AdaptiveIconOnlyLabelStyle: LabelStyle {
    let showsTitle: Bool

    func makeBody(configuration: Configuration) -> some View {
        if showsTitle {
            Label(configuration)
        } else {
            Label(configuration).labelStyle(.iconOnly)
        }
    }
}

extension LabelStyle where Self == AdaptiveIconOnlyLabelStyle {
    static func adaptiveIconOnly(_ showsTitle: Bool) -> AdaptiveIconOnlyLabelStyle {
        AdaptiveIconOnlyLabelStyle(showsTitle: showsTitle)
    }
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
        .foregroundStyle(liked ? ReefTheme.accent : .secondary)
        .buttonStyle(.reefIcon)
        .disabled(track.isPlaceholder || library.pendingLikes.contains(track.id))
        .accessibilityIdentifier("nowPlaying.like")
    }
}
