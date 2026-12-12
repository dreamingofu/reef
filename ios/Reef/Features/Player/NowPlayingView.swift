import AVKit
import SwiftUI

/// The full player sheet, in its cover's colour. It only reads the app's `PlaybackController`; dismissing it never
/// affects playback. The queue and the lyrics open as sheets over it.
struct NowPlayingView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @Environment(SourceCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The Spotify match the cover shows, while it does.
    @State private var artworkMatch: SpotifyArtworkMatch?
    @State private var tint: ArtworkTint?
    @State private var page: PlayerPage?
    /// How tall the page and everything under the cover are: the cover takes what is left. The first guess is a
    /// one-line title on a standard iPhone.
    @State private var pageHeight: CGFloat = 700
    @State private var controlsHeight: CGFloat = 270
    /// The cover has scrolled under the header, which then covers it and names the song.
    @State private var isScrolled = false

    var body: some View {
        ScrollView {
            VStack(spacing: ReefTheme.Gap.xl) {
                VStack(spacing: ReefTheme.Gap.xl) {
                    ArtworkView(url: artworkURL, identity: playback.currentTrack.flatMap(ArtworkIdentity.track),
                                cornerRadius: ReefTheme.Radius.control, provenance: $artworkMatch, tint: $tint)
                        .frame(height: artworkHeight)
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                    VStack(spacing: ReefTheme.Gap.sm) {
                        if let artworkMatch {
                            SpotifyArtworkLink(match: artworkMatch)
                                .frame(maxWidth: .infinity)
                                .padding(.top, -ReefTheme.Gap.xl)
                                .padding(.bottom, -ReefTheme.Gap.sm)
                        }
                        details
                        PlaybackTimeline()
                        TransportControls()
                        footer
                    }
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { controlsHeight = $0 }
                }
                .padding(.horizontal, ReefTheme.Gap.xl)
                if let track = playback.currentTrack {
                    LyricsPreviewCard(track: track, tint: tint) { page = .lyrics }
                        .padding(.horizontal, ReefTheme.Gap.lg)
                }
            }
            .padding(.bottom, ReefTheme.Gap.xl)
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { pageHeight = $0 }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > ReefTheme.Gap.lg
        } action: { _, isPast in
            withAnimation(.easeOut(duration: 0.15)) { isScrolled = isPast }
        }
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .background {
            LinearGradient(colors: [tint?.color ?? ReefTheme.fill, tint?.shade ?? ReefTheme.canvas],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
        .sheet(item: $page) { page in
            switch page {
            case .queue: QueueView()
            case .lyrics: LyricsView(tint: tint)
            }
        }
    }

    /// The whole page's width, as far as the title, the line, the transport and the footer leave it and the lyrics card
    /// can still peek in under them; past a small cover the page scrolls instead.
    private var artworkHeight: CGFloat {
        guard !typeSize.isAccessibilitySize, playback.currentTrack != nil else { return pageHeight * 0.36 }
        let peek: CGFloat = 60
        return max(pageHeight - controlsHeight - 2 * ReefTheme.Gap.xl - peek, 160)
    }

    private var artworkURL: URL? {
        playback.currentTrack.flatMap { settings.api.artworkURL(for: $0.id, size: ArtworkSize.header) }
    }

    /// Down, what it plays from, and the song's menu. The whole bar is also where the sheet is pulled down by.
    private var header: some View {
        HStack(spacing: 0) {
            Button("Done", systemImage: "chevron.down") { dismiss() }
                .labelStyle(.iconOnly)
                .font(.title3.weight(.semibold))
                .buttonStyle(.reefIcon)
            Text(isScrolled ? playback.currentTrack?.title ?? context : context)
                .font(.footnote.bold())
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("nowPlaying.header")
            if let track = playback.currentTrack {
                Menu {
                    TrackActions(track: track)
                    SpotifyArtworkMenuSection(match: artworkMatch)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3.weight(.semibold))
                        .frame(width: ReefTheme.minTap, height: ReefTheme.minTap)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More for \(track.title)")
                .accessibilityIdentifier("nowPlaying.more")
            } else {
                Color.clear.frame(width: ReefTheme.minTap, height: ReefTheme.minTap)
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .padding(.horizontal, ReefTheme.Gap.md)
        .padding(.top, ReefTheme.Gap.sm)
        .padding(.bottom, ReefTheme.Gap.xs)
        .background((tint?.color ?? ReefTheme.fill).opacity(isScrolled ? 1 : 0))
        .contentShape(Rectangle())
    }

    /// The song's album, when it has one.
    private var context: String {
        guard let album = playback.currentTrack?.album, !album.isEmpty else { return "Now Playing" }
        return album
    }

    /// The song with its save controls beside it (under it at accessibility text sizes).
    private var details: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReefTheme.Gap.sm))
            : AnyLayout(HStackLayout(alignment: .center, spacing: ReefTheme.Gap.sm))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(playback.currentTrack.map { $0.title.isEmpty ? "Untitled" : $0.title } ?? "Not playing")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 5)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("nowPlaying.title")
                if let track = playback.currentTrack {
                    PlaybackCaption(text: track.artist)
                        .font(.callout)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .accessibilityIdentifier("nowPlaying.status")
                    note(track)
                } else {
                    Text("Pick a song in Home, Search or Your Library.")
                        .font(.callout)
                }
            }
            .foregroundStyle(.white.opacity(0.75))
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let track = playback.currentTrack {
                HStack(spacing: 0) {
                    LikeButton(track: track)
                    PlayerDownloadButton(track: track)
                }
                .foregroundStyle(.white)
                // The glyph, not its 44 pt frame, lines up with the cover's edge.
                .padding(.trailing, typeSize.isAccessibilitySize ? 0 : -10)
            }
        }
    }

    /// Why it failed, or whose audio it is; nothing for an ordinary song.
    @ViewBuilder
    private func note(_ track: Track) -> some View {
        Group {
            if case .failed(let message) = playback.status {
                Text(message)
                    .accessibilityIdentifier("nowPlaying.message")
            } else if playback.isStreamingLibraryCopy {
                Label("From your library", systemImage: "externaldrive")
            } else if let source = catalog.matchedAudioSource(track, on: settings.address) {
                // A catalog song plays a matched YouTube recording, never the service's own audio.
                Label("\(source) · Matched audio", systemImage: "link")
                    .accessibilityIdentifier("nowPlaying.matchedAudio")
            }
        }
        .font(.footnote)
    }

    /// Where it plays, and what comes next.
    private var footer: some View {
        HStack {
            AirPlayButton()
                .frame(width: ReefTheme.minTap, height: ReefTheme.minTap)
                .accessibilityIdentifier("nowPlaying.airPlay")
            Spacer()
            Button("Queue", systemImage: "list.bullet") { page = .queue }
                .labelStyle(.iconOnly)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .buttonStyle(.reefIcon)
                .accessibilityIdentifier("nowPlaying.queue")
        }
        .padding(.horizontal, -10)
    }
}

/// The sheets over the player.
enum PlayerPage: String, Identifiable {
    case queue
    case lyrics

    var id: String { rawValue }
}

/// Under the controls: the first lines of the lyrics in a lighter step of the cover's colour, and the way to all of them.
/// Its heading is a button of its own, so the lyrics are one tap away before any scrolling.
private struct LyricsPreviewCard: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(LyricsModel.self) private var lyrics
    @Environment(ServerSettings.self) private var settings
    let track: Track
    let tint: ArtworkTint?
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            Button(action: open) {
                HStack {
                    Text("Lyrics")
                        .font(.callout.bold())
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.footnote.weight(.bold))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: ReefTheme.minTap)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the lyrics")
            .accessibilityIdentifier("nowPlaying.lyrics")
            preview
        }
        .foregroundStyle(.white)
        .padding(.horizontal, ReefTheme.Gap.lg)
        .padding(.top, ReefTheme.Gap.xs)
        .padding(.bottom, ReefTheme.Gap.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint?.lifted ?? ReefTheme.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: LyricsModel.Subject(trackID: track.id, server: settings.address)) {
            lyrics.load(track, using: settings.api)
        }
    }

    @ViewBuilder
    private var preview: some View {
        switch lyrics.state(for: track, on: settings.address) {
        case .idle, .loading:
            Text("Loading lyrics…")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.75))
        case .failed:
            Text("The lyrics didn't load. Open them to try again.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.75))
        case .loaded(.none):
            Text("Reef found no lyrics for this song.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.75))
        case .loaded(.instrumental):
            Text("This song has no words.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.75))
        case .loaded(.plain(let lines)):
            words(Array(lines.filter { !$0.isEmpty }.prefix(5)), active: nil)
        case .loaded(let synced):
            let active = synced.activeLine(at: playback.elapsed)
            let lines: [LyricLine] = if case .synced(let lines, _) = synced { lines } else { [] }
            let first = min(active ?? 0, max(lines.count - 5, 0))
            words(lines[first...].prefix(5).map { $0.text.isEmpty ? "♪" : $0.text }, active: active.map { $0 - first })
        }
    }

    private func words(_ lines: [String], active: Int?) -> some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            VStack(alignment: .leading, spacing: ReefTheme.Gap.sm) {
                ForEach(lines.indices, id: \.self) { index in
                    Text(lines[index])
                        .font(.title3.bold())
                        .foregroundStyle(.white.opacity(active == nil || index == active ? 1 : 0.65))
                }
            }
            .accessibilityHidden(true)
            Button("Show lyrics", action: open)
                .buttonStyle(WhitePillButtonStyle())
                .accessibilityIdentifier("nowPlaying.showLyrics")
        }
    }
}

/// A small white pill with dark words, on a coloured page.
struct WhitePillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.bold())
            .foregroundStyle(.black)
            .padding(.horizontal, ReefTheme.Gap.lg)
            .frame(minHeight: 32)
            .background(.white, in: Capsule())
            .frame(minHeight: ReefTheme.minTap)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Shuffle, Previous, the white Play / Pause disc, Next and Repeat on one line. At accessibility text sizes the middle
/// three keep the row and Shuffle and Repeat move under them with their names.
struct TransportControls: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: ReefTheme.Gap.lg) {
                HStack {
                    previous
                    Spacer()
                    PlayDisc()
                    Spacer()
                    next
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                ShuffleButton(identifier: "nowPlaying.shuffle")
                    .buttonStyle(.bordered)
                RepeatButton(identifier: "nowPlaying.repeat")
                    .buttonStyle(.bordered)
            }
        } else {
            HStack {
                ShuffleButton(identifier: "nowPlaying.shuffle")
                    .labelStyle(.iconOnly)
                    .buttonStyle(.reefIcon)
                Spacer(minLength: 0)
                previous
                Spacer(minLength: 0)
                PlayDisc()
                Spacer(minLength: 0)
                next
                Spacer(minLength: 0)
                RepeatButton(identifier: "nowPlaying.repeat")
                    .labelStyle(.iconOnly)
                    .buttonStyle(.reefIcon)
            }
            .font(.title3.weight(.semibold))
            // The outer glyphs, not their frames, line up with the cover's edges.
            .padding(.horizontal, -10)
        }
    }

    private var previous: some View {
        Button("Previous", systemImage: "backward.end.fill", action: playback.previous)
            .labelStyle(.iconOnly)
            .font(.system(size: 28))
            .foregroundStyle(.white)
            .buttonStyle(.reefIcon(width: 52, height: 64))
            .disabled(!playback.hasPrevious)
    }

    private var next: some View {
        Button("Next", systemImage: "forward.end.fill", action: playback.next)
            .labelStyle(.iconOnly)
            .font(.system(size: 28))
            .foregroundStyle(.white)
            .buttonStyle(.reefIcon(width: 52, height: 64))
            .disabled(!playback.hasNext)
            .accessibilityIdentifier("nowPlaying.next")
    }
}

/// A dot under a mode that is on, so it isn't said by colour alone.
private struct ModeDot: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        content
            .foregroundStyle(isOn ? ReefTheme.accent : .white)
            .tint(isOn ? ReefTheme.accent : .white)
            .overlay(alignment: .bottom) {
                Circle()
                    .fill(isOn ? ReefTheme.accent : .clear)
                    .frame(width: 4, height: 4)
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)
            }
    }
}

struct ShuffleButton: View {
    @Environment(PlaybackController.self) private var playback
    let identifier: String

    var body: some View {
        Button("Shuffle", systemImage: "shuffle") {
            playback.setShuffle(!playback.isShuffled)
        }
        .modifier(ModeDot(isOn: playback.isShuffled))
        .accessibilityValue(playback.isShuffled ? "On" : "Off")
        .accessibilityIdentifier(identifier)
    }
}

struct RepeatButton: View {
    @Environment(PlaybackController.self) private var playback
    let identifier: String

    var body: some View {
        Button("Repeat", systemImage: playback.repeatMode == .one ? "repeat.1" : "repeat") {
            playback.cycleRepeatMode()
        }
        .modifier(ModeDot(isOn: playback.repeatMode != .off))
        .accessibilityValue(value)
        .accessibilityIdentifier(identifier)
    }

    private var value: String {
        switch playback.repeatMode {
        case .off: "Off"
        case .all: "All"
        case .one: "One"
        }
    }
}

/// The system AirPlay / output route picker (AVKit's own control).
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = .white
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
    var identifier = "nowPlaying.like"

    var body: some View {
        let liked = library.isLiked(track, on: settings.address)
        Button(liked ? "Unlike" : "Like", systemImage: liked ? "heart.fill" : "heart") {
            let api = settings.api
            Task { await library.setLiked(!liked, track, using: api) }
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .foregroundStyle(liked ? ReefTheme.accent : .white)
        .buttonStyle(.reefIcon)
        .disabled(track.isPlaceholder || library.pendingLikes.contains(track.id))
        .accessibilityIdentifier(identifier)
    }
}
