import SwiftUI

/// The play queue, as a sheet over the player that grows to the whole screen: the current song with Play, what comes
/// next (reorderable) and what already played, with Shuffle and Repeat along the foot. Each row is one occurrence, so a
/// song queued twice is two rows; tapping a row plays it, swiping removes it, holding one moves it.
struct QueueView: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(\.dismiss) private var dismiss
    @State private var editMode = EditMode.inactive
    @State private var detent = PresentationDetent.fraction(0.62)

    var body: some View {
        let queue = playback.queueState
        List {
            if let current = queue.current {
                HStack(spacing: 0) {
                    QueueRow(entry: current, place: .current)
                        .accessibilityIdentifier("queue.current")
                    PlayDisc(side: 32, identifier: "queue.playPause")
                }
                .queueRow()
                .swipeActions {
                    removeButton(current)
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
                    .queueRow()
                    .accessibilityIdentifier("queue.upcoming.\(offset)")
                    .accessibilityHint("Plays this song")
                }
                .onDelete { offsets in
                    remove(offsets, from: Array(queue.upcoming))
                }
                .onMove { offsets, destination in
                    playback.moveUpcoming(fromOffsets: offsets, toOffset: destination)
                }
                if queue.upcoming.isEmpty, queue.current != nil {
                    Text(queue.repeatMode == .all ? "The queue starts over after this song." : "Nothing after this song.")
                        .font(.footnote)
                        .foregroundStyle(ReefTheme.muted)
                        .queueRow()
                }
            } header: {
                QueueHeading(title: "Next up", detail: Self.songs(queue.upcoming.count))
            }
            .listSectionSeparator(.hidden)
            if !queue.history.isEmpty {
                Section {
                    ForEach(Array(queue.history.enumerated()), id: \.element.id) { offset, entry in
                        Button {
                            playback.select(entry.id)
                        } label: {
                            QueueRow(entry: entry, place: .played)
                        }
                        .buttonStyle(.plain)
                        .queueRow()
                        .accessibilityIdentifier("queue.history.\(offset)")
                        .accessibilityHint("Plays this song")
                    }
                    .onDelete { offsets in
                        remove(offsets, from: Array(queue.history))
                    }
                } header: {
                    QueueHeading(title: "Played", detail: Self.songs(queue.history.count))
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(ReefTheme.Gap.sm)
        .environment(\.defaultMinListHeaderHeight, 0)
        .environment(\.defaultMinListRowHeight, 0)
        .environment(\.editMode, $editMode)
        .scrollContentBackground(.hidden)
        .overlay {
            if queue.entries.isEmpty {
                ContentUnavailableView("Queue Is Empty", systemImage: "list.bullet",
                                       description: Text("Play a song, or add songs with Play Next or Add to Queue."))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { header(canEdit: !queue.upcoming.isEmpty) }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .presentationDetents([.fraction(0.62), .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(ReefTheme.sheet)
        .onChange(of: queue.upcoming.isEmpty) { _, isEmpty in
            if isEmpty { editMode = .inactive }
        }
    }

    private func header(canEdit: Bool) -> some View {
        HStack(spacing: 0) {
            Text("Queue")
                .font(.headline.bold())
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if canEdit {
                Button(editMode.isEditing ? "Done" : "Edit") {
                    withAnimation {
                        editMode = editMode.isEditing ? .inactive : .active
                        // Room for the handles and the rows they move between.
                        if editMode.isEditing { detent = .large }
                    }
                }
                .font(.footnote.bold())
                .foregroundStyle(.white)
                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                .contentShape(Rectangle())
                .accessibilityIdentifier("queue.edit")
            }
            Button("Close", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .buttonStyle(.reefIcon)
                .accessibilityIdentifier("queue.close")
        }
        .padding(.leading)
        .padding(.trailing, ReefTheme.Gap.xs)
        .padding(.top, ReefTheme.Gap.lg)
        .background(ReefTheme.sheet)
    }

    /// The two modes that shape what comes next, as tiles.
    private var footer: some View {
        HStack(spacing: ReefTheme.Gap.sm) {
            ShuffleButton(identifier: "queue.shuffle")
                .buttonStyle(QueueModeStyle())
            RepeatButton(identifier: "queue.repeat")
                .buttonStyle(QueueModeStyle())
        }
        .disabled(playback.currentTrack == nil)
        .padding(.horizontal)
        .padding(.vertical, ReefTheme.Gap.sm)
        .background(ReefTheme.sheet)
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

private extension View {
    func queueRow() -> some View {
        listRowBackground(ReefTheme.sheet)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowSeparator(.hidden)
    }
}

/// A part of the queue: its name, and how many songs it holds.
private struct QueueHeading: View {
    let title: String
    let detail: String?

    var body: some View {
        HStack {
            Text(title)
                .font(.footnote.bold())
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(ReefTheme.prompt)
            }
        }
        .textCase(nil)
        .padding(.vertical, ReefTheme.Gap.sm)
        .padding(.horizontal)
        .listRowInsets(EdgeInsets())
        .background(ReefTheme.sheet)
    }
}

/// An icon over its name on a matte tile, sharing the row.
private struct QueueModeStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(StackedLabelStyle())
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(ReefTheme.fill, in: RoundedRectangle(cornerRadius: ReefTheme.Radius.control, style: .continuous))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }

    private struct StackedLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            VStack(spacing: 4) {
                configuration.icon
                    .font(.body.weight(.semibold))
                configuration.title
                    .font(.caption2.weight(.semibold))
            }
            .padding(.bottom, 4)
        }
    }
}

/// One queue row: art, title and artist (a placeholder says it is matched when played). The song that plays has a red
/// title after its moving bars; played ones step back. An upcoming row shows the handle it is held and moved by. While
/// the queue is edited the art shrinks, so a long title keeps its width beside the system's own controls. At
/// accessibility text sizes the art stays small and the text gets the full width, without line limits.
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
                    artwork(side: 44)
                    title(lineLimit: nil)
                    subtitleText(lineLimit: nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 12) {
                    artwork(side: isEditing ? artSide * 0.75 : artSide)
                    VStack(alignment: .leading, spacing: 2) {
                        title(lineLimit: 1)
                        subtitleText(lineLimit: 1)
                    }
                    Spacer(minLength: 0)
                    if place == .upcoming, !isEditing {
                        Image(systemName: "line.3.horizontal")
                            .font(.body)
                            .foregroundStyle(ReefTheme.muted)
                            .accessibilityHidden(true)
                    }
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
            .opacity(place == .played ? 0.6 : 1)
    }

    private func title(lineLimit: Int?) -> some View {
        HStack(spacing: 6) {
            if isCurrent {
                PlayingMark()
            }
            Text(entry.track.title.isEmpty ? "Untitled" : entry.track.title)
                .font(.callout)
                .foregroundStyle(isCurrent ? AnyShapeStyle(ReefTheme.accent)
                                 : entry.track.isPlaceholder || place == .played ? AnyShapeStyle(.secondary)
                                 : AnyShapeStyle(.primary))
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: lineLimit == nil)
        }
    }

    private func subtitleText(lineLimit: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if artworkMatch != nil {
                SpotifyGlyph()
            }
            Text(subtitle)
                .font(.footnote)
                .foregroundStyle(ReefTheme.muted)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: lineLimit == nil)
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
