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
                    QueueRow(entry: current, place: .current)
                        .reefRow()
                        .listRowSeparator(.hidden)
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
                        QueueRow(entry: entry, place: .upcoming)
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
                ListHeading("Up Next", detail: Self.songs(queue.upcoming.count))
            } footer: {
                if queue.upcoming.isEmpty {
                    Text(queue.repeatMode == .all ? "The queue starts over after this song." : "Nothing after this song.")
                }
            }
            if !queue.history.isEmpty {
                Section {
                    ForEach(Array(queue.history.enumerated()), id: \.element.id) { offset, entry in
                        Button {
                            playback.select(entry.id)
                        } label: {
                            QueueRow(entry: entry, place: .played)
                        }
                        .buttonStyle(.plain)
                        .reefRow()
                        .accessibilityIdentifier("queue.history.\(offset)")
                        .accessibilityHint("Plays this song")
                    }
                    .onDelete { offsets in
                        remove(offsets, from: Array(queue.history))
                    }
                } header: {
                    ListHeading("Played", detail: Self.songs(queue.history.count))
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
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !queue.upcoming.isEmpty {
                EditButton()
            }
        }
    }

    /// How many, or nothing to say for none.
    private static func songs(_ count: Int) -> String? {
        count == 0 ? nil : count == 1 ? "1 song" : "\(count) songs"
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

/// One queue row: art, title and artist (a placeholder says it is matched when played). The song that plays stands on
/// a surface with a red title and a speaker; played ones step back. While the queue is edited the art shrinks, so a
/// long title keeps its width beside the system's delete and reorder controls. At accessibility text sizes the art
/// stays small and the text gets the full width, without line limits.
struct QueueRow: View {
    enum Place {
        case current, upcoming, played
    }


    @Environment(ServerSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 48
    let entry: QueueEntry
    let place: Place
    @Environment(\.editMode) private var editMode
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
                    artwork(side: isEditing ? artSide * 0.75 : artSide)
                    VStack(alignment: .leading, spacing: 2) {
                        title(lineLimit: 2)
                        subtitleText(lineLimit: 1)
                    }
                    Spacer(minLength: 0)
                    nowPlayingMark
                }
            }
        }
        .padding(isCurrent ? ReefTheme.Gap.sm : 0)
        .background(isCurrent ? ReefTheme.surface : .clear,
                    in: RoundedRectangle(cornerRadius: ReefTheme.Radius.control, style: .continuous))
        // The surface reaches out, so the current song's art and text line up with the rows under it.
        .padding(.horizontal, isCurrent ? -ReefTheme.Gap.sm : 0)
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
            .opacity(place == .played ? 0.6 : 1)
    }

    private func title(lineLimit: Int?) -> some View {
        Text(entry.track.title.isEmpty ? "Untitled" : entry.track.title)
            .fontWeight(.medium)
            .foregroundStyle(isCurrent ? AnyShapeStyle(ReefTheme.accent)
                             : entry.track.isPlaceholder || place == .played ? AnyShapeStyle(.secondary)
                             : AnyShapeStyle(.primary))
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

    private var isCurrent: Bool { place == .current }
    private var isEditing: Bool { editMode?.wrappedValue.isEditing == true }

    private var subtitle: String {
        if entry.track.isPlaceholder {
            return entry.track.artist.isEmpty ? "Matched when played" : "\(entry.track.artist) · Matched when played"
        }
        return entry.track.artist
    }
}
