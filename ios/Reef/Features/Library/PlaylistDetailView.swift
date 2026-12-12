import SwiftUI

/// A local playlist: play it, add songs, rename or delete it, remove and reorder its songs (Edit, swipe or each row's
/// menu).
struct PlaylistDetailView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(PlaylistStore.self) private var playlists
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSearch) private var openSearch
    let id: String
    @State private var tint: ArtworkTint?
    @State private var editMode = EditMode.inactive
    @State private var isRenaming = false
    @State private var isConfirmingDelete = false
    @State private var draftName = ""

    private var state: LoadState<PlaylistDetail> { playlists.detail(id, on: settings.address) }
    private var isBusy: Bool { playlists.busy.contains(id) }

    var body: some View {
        PageStateView(state: state, failureTitle: "Playlist Didn't Load", retry: retry) { detail in
            songList(detail)
        }
        .navigationTitle(state.value?.name ?? "Playlist")
        .navigationBarTitleDisplayMode(.inline)
        // The chip that started it scrolls away with the header; Done stays in the bar.
        .toolbar {
            if editMode.isEditing {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { withAnimation { editMode = .inactive } }
                        .accessibilityIdentifier("playlist.edit")
                }
            }
        }
        .alert("Rename Playlist", isPresented: $isRenaming) {
            TextField("Name", text: $draftName, prompt: .reefPrompt("Name"))
                .accessibilityIdentifier("playlist.nameField")
            Button("Cancel", role: .cancel) {}
            Button("Rename", action: rename)
                .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog("Delete “\(state.value?.name ?? "this playlist")”?", isPresented: $isConfirmingDelete,
                            titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive, action: deletePlaylist)
        } message: {
            Text("It's deleted on the server, for every device. The songs themselves stay.")
        }
        .task(id: settings.address, reload)
    }

    private func songList(_ detail: PlaylistDetail) -> some View {
        TintedPage(title: detail.name, tint: tint) {
            VStack(alignment: .leading, spacing: 0) {
                PageHeader(art: .cover(detail.summary.coverTrackID.flatMap {
                               settings.api.artworkURL(for: $0, size: ArtworkSize.header)
                           }),
                           title: detail.name, detail: PageArt.songs(detail.tracks.count, detail.description),
                           tracks: detail.tracks, downloadKey: "saved:\(id)", tint: $tint) {
                    DownloadAllButton(tracks: detail.tracks, key: "saved:\(id)")
                    if isBusy {
                        ProgressView()
                            .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                            .accessibilityLabel("Saving")
                    } else {
                        options(detail)
                    }
                }
                tools(detail)
            }
        } rows: {
            Group {
                if detail.tracks.isEmpty {
                    Text("No songs yet. Add some from any song's menu.")
                        .foregroundStyle(.secondary)
                }
                ForEach(detail.tracks.indices, id: \.self) { index in
                    TrackRow(queue: detail.tracks, index: index, showsDownload: !editMode.isEditing,
                             playlistEntry: PlaylistEntry(playlistID: id, index: index, count: detail.tracks.count))
                        .deleteDisabled(isBusy)
                        .moveDisabled(isBusy)
                }
                .onDelete { offsets in removeRows(offsets) }
                .onMove { offsets, destination in moveRows(offsets, destination) }
            }
            .reefRow()
        }
        .environment(\.editMode, $editMode)
        .refreshable(action: reload)
    }

    /// The playlist's own tools, as chips under its actions.
    private func tools(_ detail: PlaylistDetail) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: ReefTheme.Gap.sm) {
                ChipButton(title: "Add songs", systemImage: "plus", isSelected: false, action: openSearch)
                    .accessibilityHint("Opens Search; each song's menu adds it to a playlist")
                    .accessibilityIdentifier("playlist.add")
                if !editMode.isEditing {
                    ChipButton(title: "Edit", systemImage: "list.bullet", isSelected: false) {
                        withAnimation { editMode = .active }
                    }
                    .disabled(detail.tracks.isEmpty)
                    .accessibilityHint("Reorders and removes songs")
                    .accessibilityIdentifier("playlist.edit")
                }
                ChipButton(title: "Rename", systemImage: "pencil", isSelected: false, action: askForName)
                    .accessibilityIdentifier("playlist.rename")
            }
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .disabled(isBusy)
    }

    private func options(_ detail: PlaylistDetail) -> some View {
        PageMenu(identifier: "playlist.options") {
            PageSongActions(tracks: detail.tracks)
            Button("Rename…", systemImage: "pencil", action: askForName)
            Button("Delete Playlist…", systemImage: "trash", role: .destructive) {
                isConfirmingDelete = true
            }
        }
    }

    private func askForName() {
        draftName = state.value?.name ?? ""
        isRenaming = true
    }

    private func reload() async {
        await playlists.loadDetail(id, using: settings.api)
    }

    private func retry() {
        Task { await reload() }
    }

    private func rename() {
        let api = settings.api
        let name = draftName
        Task { await playlists.rename(id, to: name, using: api) }
    }

    private func deletePlaylist() {
        let api = settings.api
        Task {
            if await playlists.delete(id, using: api) {
                dismiss()
            }
        }
    }

    private func removeRows(_ offsets: IndexSet) {
        guard offsets.count == 1, let index = offsets.first else { return }
        let api = settings.api
        Task { await playlists.remove(at: index, from: id, using: api) }
    }

    /// SwiftUI's destination counts the moved row's old place; the server's is the final index.
    private func moveRows(_ offsets: IndexSet, _ destination: Int) {
        guard offsets.count == 1, let source = offsets.first else { return }
        let target = destination > source ? destination - 1 : destination
        let api = settings.api
        Task { await playlists.move(from: source, to: target, in: id, using: api) }
    }
}

/// Picks a local playlist (or makes one) for some tracks.
struct AddToPlaylistSheet: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(PlaylistStore.self) private var playlists
    @Environment(\.dismiss) private var dismiss
    let tracks: [Track]
    @State private var isNaming = false
    @State private var newName = ""
    @State private var addingTo: String?

    var body: some View {
        NavigationStack {
            List {
                Button {
                    newName = ""
                    isNaming = true
                } label: {
                    HStack(spacing: ReefTheme.Gap.md) {
                        Image(systemName: "plus")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(ReefTheme.muted)
                            .frame(width: 56, height: 56)
                            .background(ReefTheme.fill, in: RoundedRectangle(cornerRadius: ReefTheme.Radius.cover))
                        Text("New Playlist…")
                            .font(.callout)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(playlists.isCreating || addingTo != nil)
                .accessibilityIdentifier("addTo.new")
                .sheetRow()
                Section {
                    switch playlists.summaries(on: settings.address) {
                    case .idle, .loading:
                        ProgressView()
                    case .failed(let message):
                        LoadFailedRow(message: message, retry: retry)
                    case .loaded(let rows) where rows.isEmpty:
                        Text("No playlists yet.")
                            .foregroundStyle(.secondary)
                    case .loaded(let rows):
                        ForEach(rows) { row in
                            Button {
                                add(to: row.id)
                            } label: {
                                HStack {
                                    PlaylistRowLabel(summary: row)
                                    Spacer()
                                    if addingTo == row.id {
                                        ProgressView()
                                    } else {
                                        Image(systemName: "plus.circle")
                                            .font(.title3)
                                            .foregroundStyle(ReefTheme.muted)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(addingTo != nil || playlists.busy.contains(row.id))
                            .accessibilityIdentifier("addTo.\(row.id)")
                        }
                    }
                }
                .sheetRow()
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(ReefTheme.sheet.ignoresSafeArea())
            .navigationTitle(tracks.count == 1 ? "Add “\(tracks[0].title)”" : "Add \(tracks.count) Songs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .alert("New Playlist", isPresented: $isNaming) {
                TextField("Name", text: $newName, prompt: .reefPrompt("Name"))
                    .accessibilityIdentifier("playlist.nameField")
                Button("Cancel", role: .cancel) {}
                Button("Create", action: createAndAdd)
                    .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .task(id: settings.address, reload)
            .storeAlerts()
        }
    }

    private func reload() async {
        await playlists.loadList(using: settings.api)
    }

    private func retry() {
        Task { await reload() }
    }

    private func add(to id: String) {
        let api = settings.api
        addingTo = id
        Task {
            let added = await playlists.add(tracks, to: id, using: api)
            addingTo = nil
            if added {
                dismiss()
            }
        }
    }

    private func createAndAdd() {
        let api = settings.api
        let name = newName
        Task {
            if let created = await playlists.create(named: name, using: api) {
                add(to: created.id)
            }
        }
    }
}

private extension View {
    /// A row on a sheet: flat on its grey.
    func sheetRow() -> some View {
        listRowBackground(ReefTheme.sheet)
            .listRowInsets(.vertical, 6)
            .listRowSeparator(.hidden)
            .listSectionSeparator(.hidden)
    }
}
