import SwiftUI

/// Keeps running on the server, and the ones this app started: progress, or what went wrong. A card on the Library
/// page; nothing while there are none.
struct KeepJobsCard: View {
    @Environment(ServerSettings.self) private var settings
    @Environment(KeepJobsModel.self) private var jobs

    var body: some View {
        let visible = jobs.visibleJobs(on: settings.address)
        if !visible.isEmpty {
            VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                Text("Downloading to Android")
                    .font(.callout.bold())
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
                    ForEach(visible) { job in
                        KeepJobRow(job: job)
                        if job.id != visible.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(ReefTheme.Gap.lg)
                .reefSurface()
                Text("Songs are saved on your Android server, not on this iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct KeepJobRow: View {
    let job: KeepJob

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(job.title.isEmpty ? job.trackID : job.title)
                .lineLimit(2)
            switch job.status {
            case .queued:
                Text("Waiting…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .downloading, .converting:
                ProgressView(value: job.percent, total: 100) {
                    Text(job.status == .converting ? "Converting…" : "Saving…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            case .done:
                Label("Saved on Android", systemImage: "checkmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            case .failed:
                Label([job.error, job.hint].compactMap { $0 }.joined(separator: " ").ifEmpty("It didn't work."),
                      systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
            case .other(let status):
                Text(status.capitalized)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("keep.\(job.trackID)")
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
