import SwiftUI

/// Create, from the strip or Your Library: names a new playlist on the server, then opens it. Once sent, the sheet stays
/// as it is until the server answers. Whatever goes wrong is said here, with the name kept; nothing is sent twice by
/// itself.
struct NewPlaylistSheet: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(PlaylistStore.self) private var playlists
    @Environment(\.dismiss) private var dismiss
    /// Closes the sheet for the new playlist's page.
    let open: (String) -> Void
    @State private var name = ""
    /// From the tap on Create until its answer.
    @State private var isSubmitting = false
    @FocusState private var isFocused: Bool

    private var isPending: Bool { isSubmitting || playlists.isCreating }
    private var isBlank: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        ScrollView {
            VStack(spacing: ReefTheme.Gap.xl) {
                Text("Give your playlist a name")
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: ReefTheme.Gap.sm) {
                    TextField("Playlist name", text: $name, prompt: .reefPrompt("Playlist name"))
                        .font(.title.bold())
                        .multilineTextAlignment(.center)
                        .submitLabel(.done)
                        .focused($isFocused)
                        .onSubmit(create)
                        .disabled(isPending)
                        .accessibilityIdentifier("playlist.nameField")
                    Rectangle()
                        .fill(ReefTheme.muted)
                        .frame(height: 1)
                }
                HStack(spacing: ReefTheme.Gap.lg) {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(OutlinePillButtonStyle())
                        .disabled(isPending)
                        .accessibilityIdentifier("playlist.create.cancel")
                    Button(action: create) {
                        if isPending {
                            ProgressView()
                                .tint(.white)
                                .accessibilityLabel("Creating")
                        } else {
                            Text("Create")
                        }
                    }
                    .buttonStyle(.reefProminent)
                    .controlSize(.small)
                    .disabled(isBlank || isPending)
                    .accessibilityIdentifier("playlist.create")
                }
                Text("It's saved on your Reef server, for every device.")
                    .font(.footnote)
                    .foregroundStyle(ReefTheme.muted)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, ReefTheme.Gap.xl)
            .padding(.top, 48)
        }
        .scrollBounceBehavior(.basedOnSize)
        .interactiveDismissDisabled(isPending)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground {
            LinearGradient(colors: [ReefTheme.fill, ReefTheme.canvas], startPoint: .top, endPoint: .bottom)
        }
        .storeAlerts()
        .onAppear { isFocused = true }
    }

    private func create() {
        guard !isBlank, !isPending else { return }
        isSubmitting = true
        let api = settings.api
        let name = name
        Task {
            let created = await playlists.create(named: name, using: api)
            isSubmitting = false
            if let created {
                open(created.id)
            }
        }
    }
}
