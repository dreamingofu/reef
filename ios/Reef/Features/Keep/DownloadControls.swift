import SwiftUI

// "Download to Android": every control here saves on the Android server through Reef (a keep), never audio on this
// iPhone, and deleting removes that server copy. They follow the server's word: a source that can't keep, a placeholder
// or the library's own songs get no Download; a song already on Android or on its way says so instead.

extension KeepJobsModel {
    /// Whether `track` is on Android: kept by the server's word, or its keep finished here (before the kept list is
    /// read again). A deleted copy's finished keep is forgotten, so it counts as on Android no more.
    func isOnAndroid(_ track: Track, library: LibraryModel, on server: ServerAddress) -> Bool {
        library.isKept(track, on: server) || job(for: track.id, on: server)?.status == .done
    }
}

/// A row's download control, between the song and its menu: Download, a spinner while the request is on its way, or a
/// mark once the song is on Android. Nothing while a keep runs (the row shows its progress) or for songs that can't be
/// downloaded.
struct TrackDownloadControl: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @Environment(KeepJobsModel.self) private var jobs
    @Environment(SourceCatalog.self) private var catalog
    let track: Track

    var body: some View {
        let server = settings.address
        if track.isPlaceholder || track.sourceKey == "nd" {
            EmptyView()
        } else if jobs.job(for: track.id, on: server)?.status.isActive == true {
            EmptyView()
        } else if jobs.pending.contains(track.id) {
            ProgressView()
                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                .accessibilityLabel("Sending to Android")
        } else if jobs.isOnAndroid(track, library: library, on: server) {
            // Where its Download button was: filled and red, like a like, says it is done.
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(ReefTheme.accent)
                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                .accessibilityLabel("Downloaded to Android")
                .accessibilityIdentifier("track.downloaded.\(track.id)")
        } else if catalog.canKeep(track, on: server) {
            Button("Download to Android", systemImage: "arrow.down.circle") {
                let api = settings.api
                Task { await jobs.keep(track, using: api) }
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(.secondary)
            .buttonStyle(.reefIcon)
            .accessibilityLabel("Download “\(track.title)” to Android")
            .accessibilityIdentifier("track.download.\(track.id)")
        }
    }
}

/// The player's download control: the same states as a row's, as an icon button beside Like.
struct PlayerDownloadButton: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @Environment(KeepJobsModel.self) private var jobs
    @Environment(SourceCatalog.self) private var catalog
    let track: Track

    var body: some View {
        let server = settings.address
        if track.isPlaceholder || track.sourceKey == "nd" {
            EmptyView()
        } else if jobs.isBusy(track, on: server) {
            ProgressView()
                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                .accessibilityLabel("Downloading to Android")
                .accessibilityIdentifier("nowPlaying.download")
        } else if jobs.isOnAndroid(track, library: library, on: server) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title3)
                .foregroundStyle(ReefTheme.accent)
                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                .accessibilityLabel("Downloaded to Android")
                .accessibilityIdentifier("nowPlaying.download")
        } else if catalog.canKeep(track, on: server) {
            Button("Download to Android", systemImage: "arrow.down.circle") {
                let api = settings.api
                Task { await jobs.keep(track, using: api) }
            }
            .labelStyle(.iconOnly)
            .font(.title3)
            .buttonStyle(.reefIcon)
            .accessibilityIdentifier("nowPlaying.download")
        }
    }
}

/// A playlist page's "Download to Android": every song on it the server can keep and doesn't have yet, after a
/// confirmation when there is more than one, with what happened (or why there is nothing to do) beside it. Under it at
/// accessibility text sizes.
struct DownloadAllButton: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @Environment(KeepJobsModel.self) private var jobs
    @Environment(SourceCatalog.self) private var catalog
    let tracks: [Track]
    /// The page, so its batch and its status outlast the page being opened again.
    let key: String
    @State private var isConfirming = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let server = settings.address
        let plan = KeepJobsModel.plan(tracks, isKept: { jobs.isOnAndroid($0, library: library, on: server) },
                                      canKeep: { catalog.canKeep($0, on: server) },
                                      isBusy: { jobs.isBusy($0, on: server) })
        let batch = jobs.batch(key, on: server)
        let running = batch?.isFinished == false
        let count = plan.send.count
        let allThere = !running && plan.summary.total > 0 && plan.summary.alreadyKept == plan.summary.total
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReefTheme.Gap.xs))
            : AnyLayout(HStackLayout(spacing: ReefTheme.Gap.md))
        layout {
            let title = running ? "Sending to Android…" : allThere ? "On Android" : "Download to Android"
            let icon = allThere ? "checkmark.circle" : "arrow.down.circle"
            Button {
                if count > 1 {
                    isConfirming = true
                } else {
                    start()
                }
            } label: {
                if typeSize.isAccessibilitySize {
                    // Text first, the whole width: the words keep whole at the largest sizes.
                    VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
                        Image(systemName: icon)
                            .accessibilityHidden(true)
                        Text(title)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    // Not a Label: a list row lays those out to its own icon column and squeezes the words.
                    HStack(spacing: 6) {
                        Image(systemName: icon)
                            .accessibilityHidden(true)
                        Text(title)
                            .fixedSize()
                    }
                }
            }
            .accessibilityLabel(title)
            .buttonStyle(.reefQuiet)
            .controlSize(typeSize.isAccessibilitySize ? .regular : .small)
            .disabled(running || count == 0)
            .opacity(running || count == 0 ? 0.6 : 1)
            .accessibilityHint("Saves this playlist's songs on your Android server, not on this iPhone")
            .accessibilityIdentifier("page.download")
            let status = statusText(plan: plan.summary, batch: batch)
            if !status.isEmpty {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("page.download.status")
            }
        }
        .confirmationDialog("Download \(KeepBatchSummary.songs(count)) to Android?", isPresented: $isConfirming,
                            titleVisibility: .visible) {
            Button("Download \(KeepBatchSummary.songs(count))", action: start)
        } message: {
            Text("They're saved on your Android server, not on this iPhone.")
        }
    }

    private func start() {
        let api = settings.api
        let server = api.server
        let tracks = tracks
        Task {
            await jobs.keepAll(tracks, key: key, using: api,
                               isKept: { jobs.isOnAndroid($0, library: library, on: server) },
                               canKeep: { catalog.canKeep($0, on: server) })
        }
    }

    /// The batch's own line while it runs, and after it while its songs are still on their way or some failed; else
    /// where the page stands now.
    private func statusText(plan: KeepBatchSummary, batch: KeepBatchSummary?) -> String {
        if let batch, !batch.isFinished || plan.inProgress > 0 || batch.failed + batch.notSent > 0 {
            return batch.text
        }
        guard plan.total > 0 else { return "" }
        var parts: [String] = []
        if plan.toSend > 0 {
            parts.append("\(KeepBatchSummary.songs(plan.toSend)) not on Android yet")
        } else if plan.alreadyKept == plan.total {
            parts.append(plan.total == 1 ? "On Android" : "All \(plan.total) songs are on Android")
        } else if plan.alreadyKept > 0 {
            parts.append("\(plan.alreadyKept) on Android")
        }
        if plan.inProgress > 0 { parts.append("\(plan.inProgress) downloading") }
        if plan.unsupported > 0 { parts.append("\(plan.unsupported) can't be downloaded") }
        if plan.unmatched > 0 { parts.append("\(plan.unmatched) not matched yet") }
        return parts.joined(separator: " · ")
    }
}

/// A kept song to delete from Android, as confirmed: the song and the server it was asked on.
struct KeptDeletionRequest: Identifiable {
    let id = UUID()
    let track: Track
    let server: ServerAddress
}

extension EnvironmentValues {
    /// Asks to delete a kept song's copy on Android (a confirmation first).
    @Entry var deleteKept: @MainActor (Track) -> Void = { _ in }
}

extension View {
    /// Hosts the "Delete from Android" confirmation for every menu and row under it.
    func keptDeletionDialog() -> some View {
        modifier(KeptDeletionDialog())
    }
}

/// The confirmation says what goes (the copy on Android) and what stays (likes, playlists) first, then names the song
/// once. A system alert: at the largest text sizes its words scroll above its buttons, so all of it can be read before
/// Delete.
/// It is bound to the song and the server it was asked on: confirmed after a server change, nothing is sent.
private struct KeptDeletionDialog: ViewModifier {
    @Environment(ServerSettings.self) private var settings
    @Environment(LibraryModel.self) private var library
    @State private var request: KeptDeletionRequest?

    func body(content: Content) -> some View {
        content
            .environment(\.deleteKept) { track in
                request = KeptDeletionRequest(track: track, server: settings.address)
            }
            .alert("Delete from Android?", isPresented: Binding(get: { request != nil },
                                                                set: { if !$0 { request = nil } }),
                   presenting: request) { request in
                Button("Cancel", role: .cancel) {}
                Button("Delete from Android", role: .destructive) { confirm(request) }
                    .accessibilityIdentifier("kept.delete.confirm")
            } message: { request in
                // What goes and what stays first; the song (a title can be long) last, on its own.
                Text("Only the copy on your Android server is deleted. Your likes and playlists keep it.\n\n"
                     + "Song: “\(name(request.track))”")
            }
    }

    private func name(_ track: Track) -> String {
        track.title.isEmpty ? "this song" : track.title
    }

    private func confirm(_ request: KeptDeletionRequest) {
        let api = settings.api
        Task { await library.deleteKept(request.track, confirmedOn: request.server, using: api) }
    }
}
