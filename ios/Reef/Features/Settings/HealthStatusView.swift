import SwiftUI

struct HealthStatusView: View {
    let state: LoadState<ServerHealth>

    var body: some View {
        switch state {
        case .idle:
            Text("Not checked")
                .foregroundStyle(.secondary)
        case .loading:
            ProgressView("Checking")
        case .failed(let message):
            Label(message, systemImage: "xmark.octagon")
                .foregroundStyle(.red)
                .accessibilityIdentifier("server.status")
        case .loaded(let health):
            LabeledContent("Reef", value: health.reef)
                .accessibilityIdentifier("server.status")
            LabeledContent("Sources", value: health.providers.joined(separator: ", "))
                .accessibilityIdentifier("server.sources")
        }
    }
}
