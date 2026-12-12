import SwiftUI

/// How Settings is shown: its own tab, or a sheet over the app (the gear on each page) with a Done button.
enum SettingsPresentation {
    case tab
    case sheet
}

/// Settings: the server address, its status, and its service connections. The tab and the sheet are the same
/// screen over the same settings and services.
struct SettingsView: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(ProviderConnections.self) private var connections
    @Environment(SourceCatalog.self) private var catalog
    @Environment(\.dismiss) private var dismiss
    @State private var model = ConnectionModel()
    /// Stops playback and forgets the old server's library (the app's `serverDidChange`).
    let onServerChange: () -> Void
    var presentation = SettingsPresentation.sheet

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server address", text: $model.draft, prompt: .reefPrompt("Server address"))
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("server.address")
                    Button("Save and Check", action: save)
                } header: {
                    Text("Server")
                } footer: {
                    if let message = model.validationMessage {
                        Text(message)
                            .foregroundStyle(.red)
                    } else {
                        Text("Reef's address on your tailnet. Changing it stops playback.")
                    }
                }
                .reefFormRow()
                Section("Status") {
                    HealthStatusView(state: model.health)
                }
                .reefFormRow()
                ProviderConnectionsSection()
                    .reefFormRow()
            }
            .reefCanvas()
            .navigationTitle("Settings")
            .toolbarTitleDisplayMode(presentation == .sheet ? .inline : .inlineLarge)
            .toolbar {
                if presentation == .sheet {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("settings.done")
                    }
                }
            }
            .task {
                await model.start(with: settings)
            }
            .task(id: settings.address) {
                // Reading the services never connects; the source list says which sources are on.
                let api = settings.api
                await connections.load(using: api)
                await catalog.load(using: api)
            }
            .onDisappear {
                connections.settingsDidClose()
            }
        }
    }

    private func save() {
        Task {
            await model.apply(settings: settings, onServerChange: onServerChange)
        }
    }
}
