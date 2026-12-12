import AuthenticationServices
import SwiftUI

/// Settings › Services: each provider service's connection through the owner's own Reef server, separate from whether
/// its source is on. The rows load from `SettingsView` (a lazy Form row's task can stop and start as it scrolls).
struct ProviderConnectionsSection: View {
    @Environment(ProviderConnections.self) private var connections
    @Environment(ServerSettings.self) private var settings
    @Environment(SourceCatalog.self) private var catalog
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @FocusState private var linkFieldFocused: Bool

    var body: some View {
        @Bindable var connections = connections
        Section {
            switch connections.list(on: settings.address) {
            case .idle, .loading:
                ProgressView("Checking services…")
                    .accessibilityIdentifier("connections.loading")
            case .failed(let message):
                VStack(alignment: .leading, spacing: 8) {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("connections.error")
                    Button("Try Again", action: refresh)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("connections.retry")
                }
            case .loaded(let rows):
                ForEach(rows) { row in
                    ProviderConnectionRow(row: row, sourceOn: sourceOn(row.key),
                                          connect: { connect(row.key) },
                                          cancel: { connections.cancel(row.key) },
                                          disconnect: { disconnect(row.key) })
                }
                if let key = connections.awaitingKey {
                    manualEntry(for: key, text: $connections.manualCallback)
                }
                Button("Refresh Services", systemImage: "arrow.clockwise", action: refresh)
                    .accessibilityIdentifier("connections.refresh")
            }
        } header: {
            Text("Services")
        } footer: {
            Text("Signing in and searching are separate. An account is linked here; its search source is turned on or off "
                + "in Reef's web settings.\n\nTIDAL signs in on its official page, and your own Reef server keeps that "
                + "sign-in; no passwords or keys are entered on this phone. Amazon Music, Deezer and Qobuz need provider "
                + "access set up on the server first.")
        }
    }

    private func manualEntry(for key: ProviderKey, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("If \(key.name) sign-in doesn't come back by itself, paste the \(SessionGrant.redirectURI) link it "
                + "shows.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            // Secure: the link carries a one-time code, which never shows on screen or to accessibility.
            SecureField("Sign-in link", text: text, prompt: .reefPrompt("Sign-in link"))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
                .accessibilityLabel("Sign-in link")
                .accessibilityValue(text.wrappedValue.isEmpty ? "Empty" : "Entered, hidden")
                .focused($linkFieldFocused)
                .submitLabel(.go)
                .onSubmit(submitManualCallback)
                .accessibilityIdentifier("connections.manual.field")
            Button("Use Link", action: submitManualCallback)
                .buttonStyle(.borderless)
                .disabled(text.wrappedValue.isEmpty)
                .accessibilityIdentifier("connections.manual.submit")
            if let message = connections.manualMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("connections.manual.message")
            }
        }
    }

    /// Whether this server lists the service's source as on; nil until its source list is known.
    private func sourceOn(_ key: ProviderKey) -> Bool? {
        guard case .loaded(let sources) = catalog.sources(on: settings.address) else { return nil }
        return sources.contains { $0.key == key.rawValue }
    }

    private func connect(_ key: ProviderKey) {
        let api = settings.api
        let authenticator = SystemWebAuthenticator(session: webAuthenticationSession)
        Task {
            await connections.connect(key, using: api, authenticator: authenticator)
        }
    }

    private func disconnect(_ key: ProviderKey) {
        let api = settings.api
        Task {
            await connections.disconnect(key, using: api)
        }
    }

    private func submitManualCallback() {
        linkFieldFocused = false  // the keyboard goes, so the answer under the field shows
        Task {
            await connections.submitManualCallback()
        }
    }

    private func refresh() {
        let api = settings.api
        Task {
            await connections.refresh(using: api)
        }
    }
}
