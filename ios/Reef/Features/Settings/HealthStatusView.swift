import SwiftUI

/// Whether the Reef server answers, in words, and what its searches cover. "Connected" is said only when the server
/// itself says it is well; its own codes never show.
struct HealthStatusView: View {
    @Environment(SourceCatalog.self) private var catalog
    @Environment(ServerSettings.self) private var settings
    let state: LoadState<ServerHealth>

    var body: some View {
        switch state {
        case .idle:
            row("Not checked yet", systemImage: "circle", tint: .secondary)
        case .loading:
            ProgressView("Checking the server")
        case .failed(let message):
            VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
                row("Not connected", systemImage: "xmark.octagon", tint: .red)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("server.status")
        case .loaded(let health):
            Group {
                if health.reef == "ok" {
                    row("Connected", systemImage: "checkmark.circle.fill", tint: .green)
                } else {
                    row("Answers, but reports a problem", systemImage: "exclamationmark.triangle", tint: .orange)
                }
            }
            .accessibilityIdentifier("server.status")
            sources(health.providers)
        }
    }

    /// The four sources Reef searches, each on or off on this server.
    private func sources(_ on: [String]) -> some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.lg) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Search sources")
                    .font(.callout)
                Text("Turned on or off on the Reef server.")
                    .font(.footnote)
                    .foregroundStyle(ReefTheme.muted)
            }
            ForEach(SourceCatalog.providerOrder, id: \.self) { key in
                HStack(spacing: ReefTheme.Gap.md) {
                    SourceLogo(key: key, size: 28)
                    Text(catalog.names(of: [key], on: settings.address))
                        .font(.callout)
                    Spacer()
                    Text(on.contains(key) ? "On" : "Off")
                        .font(.footnote)
                        .foregroundStyle(on.contains(key) ? AnyShapeStyle(.white) : AnyShapeStyle(ReefTheme.muted))
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Search sources on this server: \(catalog.names(of: on, on: settings.address))")
        .accessibilityIdentifier("server.sources")
    }

    private func row(_ status: String, systemImage: String, tint: Color) -> some View {
        LabeledContent("Reef server") {
            Label(status, systemImage: systemImage)
                .labelStyle(.titleAndIcon)
                .font(.footnote.weight(.medium))
                .foregroundStyle(tint)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}
