import SwiftUI

/// One service in Settings › Services: its account (signed in or not) and, apart from that, whether searches use it as
/// a source, then what the owner can do.
/// Only a marked TIDAL row offers Connect; setup and server updates are said in this app's own fixed words.
struct ProviderConnectionRow: View {
    @Environment(ProviderConnections.self) private var connections
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let row: ProviderConnection
    /// Whether the server lists the service's source as on; nil while unknown.
    let sourceOn: Bool?
    let connect: () -> Void
    let cancel: () -> Void
    let disconnect: () -> Void

    private var phase: ProviderConnections.Phase { connections.phase(row.key) }
    /// Another service's Connect (or its Cancel) is still going: one at a time.
    private var otherBusy: Bool { connections.busyKey.map { $0 != row.key } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(row.name)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            fact("Account") {
                Label(statusText, systemImage: statusIcon)
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(statusTint)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(row.name) account, \(statusText)")
            .accessibilityIdentifier("connection.\(row.key.rawValue).status")
            if let sourceOn {
                fact("Search source") {
                    Text(sourceOn ? "On" : "Off")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(row.name): Search source, \(sourceOn ? "On" : "Off")")
                .accessibilityIdentifier("connection.\(row.key.rawValue).source")
            }
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("connection.\(row.key.rawValue).detail")
            }
            if let message = connections.messages[row.key] {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("connection.\(row.key.rawValue).message")
            }
            actions
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var actions: some View {
        let id = row.key.rawValue
        switch phase {
        case .starting, .verifying:
            HStack {
                ProgressView()
                Text(phase == .starting ? "Opening \(row.name) sign-in…" : "Waiting for \(row.name) sign-in…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("connection.\(id).cancel")
            }
        case .completing, .cancelling, .disconnecting:
            HStack {
                ProgressView()
                Text(phase == .completing ? "Finishing…" : phase == .cancelling ? "Cancelling…" : "Disconnecting…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .idle:
            HStack(spacing: 16) {
                if row.canAuthorize {
                    if row.state == .verificationRequired {
                        Button("Sign In Again", action: connect)
                            .disabled(otherBusy)
                            .accessibilityIdentifier("connection.\(id).verify")
                    } else {
                        Button("Sign In with \(row.name)", action: connect)
                            .disabled(otherBusy)
                            .accessibilityIdentifier("connection.\(id).connect")
                    }
                }
                // Disconnect only forgets the server's session: offered for any session it says it holds.
                if row.state == .connected || row.state == .verificationRequired {
                    Button("Disconnect", role: .destructive, action: disconnect)
                        .accessibilityIdentifier("connection.\(id).disconnect")
                }
            }
            .buttonStyle(.borderless)
        }
    }

    /// A fact and its value: side by side while both fit; stacked at accessibility sizes, so a status never breaks
    /// mid-word.
    private func fact<Value: View>(_ name: String, @ViewBuilder value: () -> Value) -> some View {
        factLayout {
            Text(name)
                .foregroundStyle(.secondary)
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer()
            }
            value()
        }
        .font(.subheadline)
    }

    private var factLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
    }

    private var statusText: String {
        switch row.availability {
        case .needsServerUpdate: return "Update Reef"
        case .unavailable: return "Unavailable"
        case .setup: return "Setup needed"
        case .connected: return row.key == .td ? "Account linked" : "Connected"
        case .authorizable:
            switch row.state {
            case .pending: return "Sign-in started"
            case .verificationRequired: return "Sign in again"
            case .expired: return "Sign-in expired"
            default: return "Not linked"
            }
        }
    }

    /// What the state means here, in fixed words: never the server's free text.
    private var detail: String? {
        switch row.availability {
        case .needsServerUpdate:
            "This Reef server doesn't offer direct connections yet. Update Reef on the server."
        case .setup(let text):
            text
        case .connected where row.playbackUnverified:
            "Playback unverified: Reef checks each track when it plays."
        case .authorizable where row.state != .pending:
            "Signs in on \(row.name)'s own page. Your Reef server keeps the sign-in, not this phone."
        case .unavailable, .connected, .authorizable:
            nil
        }
    }

    private var statusIcon: String {
        switch row.availability {
        case .needsServerUpdate: "arrow.up.circle"
        case .unavailable: "xmark.octagon"
        case .setup: "wrench.and.screwdriver"
        case .connected: "checkmark.circle.fill"
        case .authorizable:
            switch row.state {
            case .pending: "clock"
            case .verificationRequired, .expired: "exclamationmark.triangle"
            default: "circle"
            }
        }
    }

    private var statusTint: Color {
        switch row.availability {
        case .connected: .green
        case .needsServerUpdate, .unavailable, .setup: .orange
        case .authorizable: row.state == .verificationRequired || row.state == .expired ? .orange : .secondary
        }
    }
}
