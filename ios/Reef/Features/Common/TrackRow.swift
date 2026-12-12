import SwiftUI

/// One track in a list; tapping it plays the list from this track. Its menu (and long press) holds the rest.
struct TrackRow: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @Environment(KeepJobsModel.self) private var jobs
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 48
    let queue: [Track]
    let index: Int
    /// Shown instead of the art (album pages).
    var number: Int?
    /// Set when the row is a local playlist's entry: its menu can move and remove it.
    var playlistEntry: PlaylistEntry?
    /// Runs on a tap, just before the row plays (Search dismisses its keyboard); the menus never run it.
    var onSelect: (() -> Void)?
    /// At accessibility text sizes, caps the art, bounds the artist to two lines and moves the duration (or the
    /// now-playing cue) to a line under it, so the text keeps the row's width (Search).
    var adaptsToAccessibilityText = false
    /// The Spotify match the row's art shows, while it does.
    @State private var artworkMatch: SpotifyArtworkMatch?

    private var track: Track { queue[index] }
    private var isCurrent: Bool { playback.currentTrack?.id == track.id }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: play) {
                HStack(spacing: 12) {
                    leading
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title.isEmpty ? "Untitled" : track.title)
                            .fontWeight(.medium)
                            .foregroundStyle(titleStyle)
                            .lineLimit(stacksDuration ? 3 : 2)
                        HStack(spacing: 4) {
                            if artworkMatch != nil {
                                SpotifyGlyph()
                            }
                            Text(subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(stacksDuration ? 2 : 1)
                            // Beside the artist, so the title keeps the row's width on a compact phone.
                            if !stacksDuration, let duration = track.duration {
                                Text("· \(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))")
                                    .font(.subheadline)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                                    .accessibilityLabel(Duration.seconds(duration)
                                        .formatted(.time(pattern: .minuteSecond)))
                            }
                        }
                        if stacksDuration {
                            trailing
                        }
                    }
                    Spacer(minLength: ReefTheme.Gap.sm)
                    if !stacksDuration {
                        trailing
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("track.\(track.id)")
            .accessibilityHint(track.isPlaceholder ? "Finds this song, then plays it" : "Plays this song")
            .spotifyArtworkAccessibility(number == nil ? artworkMatch : nil)
            // At accessibility text sizes the title keeps the width; Download stays in the menu and the player.
            if !typeSize.isAccessibilitySize {
                TrackDownloadControl(track: track)
            }
            TrackMenu(track: track, playlistEntry: playlistEntry, artworkMatch: number == nil ? artworkMatch : nil)
        }
        // The menu's glyph, not its 44 pt frame, lines up with the page's edge.
        .padding(.trailing, -ReefTheme.Gap.md)
        .contextMenu {
            TrackActions(track: track, playlistEntry: playlistEntry)
            SpotifyArtworkMenuSection(match: number == nil ? artworkMatch : nil)
        }
    }

    @ViewBuilder
    private var leading: some View {
        if let number {
            Text(number, format: .number)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: artSide * 0.6)
        } else {
            let side = stacksDuration ? min(artSide, 56) : artSide
            ArtworkView(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.row), identity: .track(track),
                        provenance: $artworkMatch) {
                queue.following(index).map { track in
                    ArtworkPreload(url: settings.api.artworkURL(for: track.id, size: ArtworkSize.row),
                                   identity: .track(track))
                }
            }
            .frame(width: side, height: side)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if isCurrent {
            Image(systemName: "speaker.wave.2.fill")
                .foregroundStyle(.tint)
                .accessibilityLabel("Now playing")
        } else if let job = jobs.job(for: track.id, on: settings.address), job.status.isActive {
            ProgressView(value: job.percent, total: 100)
                .progressViewStyle(.circular)
                .accessibilityLabel("Downloading to Android, \(Int(job.percent)) percent")
        } else if stacksDuration, let duration = track.duration {
            Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    /// Red on the song that plays, which its speaker mark also says.
    private var titleStyle: AnyShapeStyle {
        if isCurrent { return AnyShapeStyle(ReefTheme.accent) }
        return track.isPlaceholder ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
    }

    private var stacksDuration: Bool {
        adaptsToAccessibilityText && typeSize.isAccessibilitySize
    }

    private var subtitle: String {
        if track.isPlaceholder {
            let artist = track.artist.isEmpty ? "" : "\(track.artist) · "
            return artist + "Matched when played"
        }
        return track.artist.isEmpty ? (track.album ?? "") : track.artist
    }

    private func play() {
        onSelect?()
        playback.play(queue, startingAt: index)
    }
}

/// A row's place in a local playlist.
struct PlaylistEntry: Hashable {
    let playlistID: String
    let index: Int
    let count: Int
}

/// The "More" button of a track.
struct TrackMenu: View {
    let track: Track
    var playlistEntry: PlaylistEntry?
    /// The Spotify match the track's art shows, if it does: the menu links to it.
    var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        Menu {
            TrackActions(track: track, playlistEntry: playlistEntry)
            SpotifyArtworkMenuSection(match: artworkMatch)
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .tint(Color.secondary)
        .accessibilityLabel("More for \(track.title)")
        .accessibilityIdentifier("track.more.\(track.id)")
    }
}

/// What can be done with a track: queue it next or last, like, download it to (or delete it from) the Android server,
/// add to a playlist, open its album or artist, and (in a playlist) move or remove it. Only actions that work for this
/// track are offered.
struct TrackActions: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistStore.self) private var playlists
    @Environment(KeepJobsModel.self) private var jobs
    @Environment(SourceCatalog.self) private var catalog
    @Environment(\.openRoute) private var openRoute
    @Environment(\.addToPlaylist) private var addToPlaylist
    @Environment(\.deleteKept) private var deleteKept
    let track: Track
    var playlistEntry: PlaylistEntry?

    var body: some View {
        Section {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                playback.playNext([track])
            }
            Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
                playback.addToQueue([track])
            }
        }
        if !track.isPlaceholder {
            let liked = library.isLiked(track, on: settings.address)
            Button(liked ? "Unlike" : "Like", systemImage: liked ? "heart.slash" : "heart") {
                let api = settings.api
                Task { await library.setLiked(!liked, track, using: api) }
            }
            .disabled(library.pendingLikes.contains(track.id))
            Button("Add to Playlist…", systemImage: "text.badge.plus") {
                addToPlaylist([track])
            }
            keepAction
        }
        if let album = track.albumID {
            Button("Go to Album", systemImage: "square.stack") {
                openRoute(.album(album))
            }
        }
        if let artist = track.artists.first(where: { $0.id != nil }), let id = artist.id {
            Button("Go to \(artist.name)", systemImage: "music.mic") {
                openRoute(.artist(id))
            }
        }
        if let entry = playlistEntry {
            Section {
                Button("Move Up", systemImage: "arrow.up") { move(entry, by: -1) }
                    .disabled(entry.index == 0 || playlists.busy.contains(entry.playlistID))
                Button("Move Down", systemImage: "arrow.down") { move(entry, by: 1) }
                    .disabled(entry.index >= entry.count - 1 || playlists.busy.contains(entry.playlistID))
                Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive) {
                    let api = settings.api
                    Task { await playlists.remove(at: entry.index, from: entry.playlistID, using: api) }
                }
                .disabled(playlists.busy.contains(entry.playlistID))
            }
        }
    }

    @ViewBuilder
    private var keepAction: some View {
        let server = settings.address
        if let job = jobs.job(for: track.id, on: server), job.status.isActive {
            Button("Downloading to Android…", systemImage: "arrow.down.circle") {}
                .disabled(true)
        } else if jobs.isOnAndroid(track, library: library, on: server) {
            if track.sourceKey != "nd" {
                Button("Delete from Android…", systemImage: "trash", role: .destructive) {
                    deleteKept(track)
                }
                .disabled(library.pendingDelete != nil)
            }
        } else if catalog.canKeep(track, on: server) {
            Button("Download to Android", systemImage: "arrow.down.circle") {
                let api = settings.api
                Task { await jobs.keep(track, using: api) }
            }
            .disabled(jobs.pending.contains(track.id))
        }
    }

    private func move(_ entry: PlaylistEntry, by offset: Int) {
        let api = settings.api
        Task { await playlists.move(from: entry.index, to: entry.index + offset, in: entry.playlistID, using: api) }
    }
}
