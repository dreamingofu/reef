import SwiftUI

/// A failed load: what went wrong and a Retry button. As a whole screen (`isPage`) it scrolls when large text
/// makes it taller than the screen; inside a list it scrolls with the list.
struct LoadFailedView: View {
    let title: String
    let message: String
    var isPage = true
    let retry: () -> Void

    var body: some View {
        if isPage {
            content.statePage()
        } else {
            content
        }
    }

    private var content: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Retry", action: retry)
                .buttonStyle(.reefProminent)
                .accessibilityIdentifier("state.retry")
        }
    }
}

extension View {
    /// A whole-screen state (empty, failed): centred while it fits, scrollable once large text makes it taller
    /// than the screen, so its description and buttons stay reachable above the mini player and tab bar.
    func statePage() -> some View {
        modifier(StatePage())
    }
}

private struct StatePage: ViewModifier {
    func body(content: Content) -> some View {
        GeometryReader { proxy in
            ScrollView {
                content
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// The same, as a list row (a section that failed while the rest of the list loaded).
struct LoadFailedRow: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            Button("Retry", action: retry)
                .buttonStyle(.reefQuiet)
                .controlSize(.small)
        }
    }
}

extension View {
    /// Shows a store's write error as an alert; dismissing it clears it.
    func errorAlert(_ message: Binding<String?>) -> some View {
        alert("Something Went Wrong", isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

/// The app-wide stores' write errors (likes, playlists, keeps) as one alert; dismissing it clears them.
struct StoreAlerts: ViewModifier {
    /// Nothing covers this page; under a sheet the message is the sheet's to show.
    let isFrontmost: Bool
    @Environment(LibraryModel.self) private var library
    @Environment(PlaylistStore.self) private var playlists
    @Environment(KeepJobsModel.self) private var jobs

    func body(content: Content) -> some View {
        content.errorAlert(Binding(
            get: { isFrontmost ? library.message ?? playlists.message ?? jobs.message : nil },
            set: { _ in
                library.message = nil
                playlists.message = nil
                jobs.message = nil
            }
        ))
    }
}

extension View {
    func storeAlerts(isFrontmost: Bool = true) -> some View {
        modifier(StoreAlerts(isFrontmost: isFrontmost))
    }
}
