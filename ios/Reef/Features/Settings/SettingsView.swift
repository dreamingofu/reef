import SwiftUI

/// Settings, a sheet over any page: the server's address and its status, in flat sections under bold headings.
struct SettingsView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(SourceCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var model = ConnectionModel()
    /// Stops playback and forgets the old server's library (the app's `serverDidChange`).
    let onServerChange: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ReefTheme.Gap.xl) {
                    server
                    Rectangle()
                        .fill(ReefTheme.outline)
                        .frame(height: 1)
                        .padding(.horizontal, -ReefTheme.Gap.lg)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: ReefTheme.Gap.lg) {
                        SectionTitle("Status")
                        HealthStatusView(state: model.health)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, ReefTheme.Gap.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .reefCanvas()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done", systemImage: "chevron.down") { dismiss() }
                        .tint(.white)
                        .accessibilityIdentifier("settings.done")
                }
            }
            .task {
                await model.start(with: settings)
            }
            .task(id: settings.address) {
                await catalog.load(using: settings.api)
            }
        }
    }

    private var server: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.lg) {
            SectionTitle("Server")
            VStack(alignment: .leading, spacing: ReefTheme.Gap.sm) {
                Text("Server address")
                    .font(.callout)
                TextField("Server address", text: $model.draft, prompt: .reefPrompt("Server address"))
                    .font(.callout)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(save)
                    .padding(.horizontal, ReefTheme.Gap.md)
                    .frame(minHeight: ReefTheme.minTap)
                    .reefSurface(ReefTheme.fill, radius: ReefTheme.Radius.control)
                    .accessibilityIdentifier("server.address")
                if let message = model.validationMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(ReefTheme.accent)
                } else {
                    Text("Reef's address on your tailnet. Changing it stops playback.")
                        .font(.footnote)
                        .foregroundStyle(ReefTheme.muted)
                }
            }
            Button("Save and Check", action: save)
                .buttonStyle(OutlinePillButtonStyle())
        }
    }

    private func save() {
        Task {
            await model.apply(settings: settings, onServerChange: onServerChange)
        }
    }
}
