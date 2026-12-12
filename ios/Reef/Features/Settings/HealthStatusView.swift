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
            VStack(alignment: .leading, spacing: ReefTheme.Gap.xs) {
                Text("Search sources")
                Text(catalog.names(of: health.providers, on: settings.address))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("server.sources")
        }
    }

    private func row(_ status: String, systemImage: String, tint: Color) -> some View {
        LabeledContent("Reef server") {
            Label(status, systemImage: systemImage)
                .labelStyle(.titleAndIcon)
                .foregroundStyle(tint)
        }
        .accessibilityElement(children: .combine)
    }
}
