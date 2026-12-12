import SwiftUI

/// The play queue: the current row, what comes next (reorderable) and what already played. Each row is one
/// occurrence, so a song queued twice is two rows; tapping a row plays it, swiping removes it.
struct QueueView: View {
    @Environment(PlaybackController.self) private var playback

    var body: some View {
        let queue = playback.queueState
        List {
            if let current = queue.current {
                Section(heading: "Now Playing") {
                    QueueRow(entry: current, isCurrent: true)
                        .reefRow()
                        .accessibilityIdentifier("queue.current")
                        .swipeActions {
                            removeButton(current)
                        }
                }
            }
            Section {
                ForEach(Array(queue.upcoming.enumerated()), id: \.element.id) { offset, entry in
                    Button {
                        playback.select(entry.id)
                    } label: {
                        QueueRow(entry: entry, isCurrent: false)
                    }
                    .buttonStyle(.plain)
                    .reefRow()
                    .accessibilityIdentifier("queue.upcoming.\(offset)")
                    .accessibilityHint("Plays this song")
                }
                .onDelete { offsets in
                    remove(offsets, from: Array(queue.upcoming))
                }
                .onMove { offsets, destination in
                    playback.moveUpcoming(fromOffsets: offsets, toOffset: destination)
                }
            } header: {
                ListHeading("Up Next")
            } footer: {
                if queue.upcoming.isEmpty {
                    Text(queue.repeatMode == .all ? "The queue starts over after this song." : "Nothing after this song.")
                }
            }
            if !queue.history.isEmpty {
                Section(heading: "Played") {
                    ForEach(Array(queue.history.enumerated()), id: \.element.id) { offset, entry in
                        Button {
                            playback.select(entry.id)
                        } label: {
                            QueueRow(entry: entry, isCurrent: false)
                        }
                        .buttonStyle(.plain)
                        .reefRow()
                        .accessibilityIdentifier("queue.history.\(offset)")
                        .accessibilityHint("Plays this song")
                    }
                    .onDelete { offsets in
                        remove(offsets, from: Array(queue.history))
                    }
                }
            }
        }
        .overlay {
            if queue.entries.isEmpty {
                ContentUnavailableView("Queue Is Empty", systemImage: "list.bullet",
                                       description: Text("Play a song, or add songs with Play Next or Add to Queue."))
            }
        }
        .reefList()
        .navigationTitle("Queue")
        .toolbar {
            if !queue.upcoming.isEmpty {
                EditButton()
            }
        }
    }

    private func removeButton(_ entry: QueueEntry) -> some View {
        Button("Remove", systemImage: "minus.circle", role: .destructive) {
            playback.remove(entry.id)
        }
    }

    private func remove(_ offsets: IndexSet, from rows: [QueueEntry]) {
        for id in offsets.map({ rows[$0].id }) {
            playback.remove(id)
        }
    }
}

/// One queue row: art, title and artist (a placeholder says it is matched when played). At accessibility text
/// sizes the art stays small and the text gets the full width, without line limits.
struct QueueRow: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 48
    let entry: QueueEntry
    let isCurrent: Bool
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        artwork(side: 44)
                        Spacer(minLength: 0)
                        nowPlayingMark
                    }
                    title(lineLimit: nil)
                    subtitleText(lineLimit: nil)
                }
            } else {
                HStack(spacing: 12) {
                    artwork(side: artSide)
                    VStack(alignment: .leading, spacing: 2) {
                        title(lineLimit: 2)
                        subtitleText(lineLimit: 1)
                    }
                    Spacer(minLength: 0)
                    nowPlayingMark
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .spotifyArtworkAccessibility(artworkMatch)
        .contextMenu {
            SpotifyArtworkMenuSection(match: artworkMatch)
        }
    }

    private func artwork(side: CGFloat) -> some View {
        ArtworkView(url: settings.api.artworkURL(for: entry.track.id, size: ArtworkSize.row),
                    identity: .track(entry.track), provenance: $artworkMatch)
            .frame(width: side, height: side)
    }

    private func title(lineLimit: Int?) -> some View {
        Text(entry.track.title.isEmpty ? "Untitled" : entry.track.title)
            .fontWeight(.medium)
            .foregroundStyle(isCurrent ? AnyShapeStyle(ReefTheme.accent)
                             : entry.track.isPlaceholder ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: lineLimit == nil)
    }

    private func subtitleText(lineLimit: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if artworkMatch != nil {
                SpotifyGlyph()
            }
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: lineLimit == nil)
        }
    }

    @ViewBuilder
    private var nowPlayingMark: some View {
        if isCurrent {
            Image(systemName: "speaker.wave.2.fill")
                .foregroundStyle(.tint)
                .accessibilityLabel("Now playing")
        }
    }

    private var subtitle: String {
        if entry.track.isPlaceholder {
            return entry.track.artist.isEmpty ? "Matched when played" : "\(entry.track.artist) · Matched when played"
        }
        return entry.track.artist
    }
}
