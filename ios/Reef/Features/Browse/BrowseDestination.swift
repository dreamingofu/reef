import SwiftUI

/// The page for a route, in any tab's navigation stack.
struct BrowseDestination: View {
    let route: BrowseRoute

    var body: some View {
        switch route {
        case .album(let id): AlbumView(id: id)
        case .artist(let id): ArtistView(id: id)
        case .remotePlaylist(let id): RemotePlaylistView(id: id)
        case .mood(let params, let title): MoodView(params: params, title: title)
        case .search(let query): QueryResultsView(query: query)
        case .localPlaylist(let id): PlaylistDetailView(id: id)
        case .kept: KeptSongsView()
        case .liked: LikedSongsView()
        }
    }
}

/// The pages pushed on a tab's stack. An object, so the root can return a tab to its first page even while
/// TabView keeps that tab's content.
@MainActor
@Observable
final class BrowsePath {
    var routes: [BrowseRoute] = []
}

/// A navigation stack whose pages are `BrowseRoute`s; track menus push onto it through `openRoute`. It keeps its
/// own path unless it is given one.
struct BrowseStack<Root: View>: View {
    var path: BrowsePath?
    @State private var ownPath = BrowsePath()
    @ViewBuilder let root: () -> Root

    var body: some View {
        @Bindable var stack = path ?? ownPath
        NavigationStack(path: $stack.routes) {
            root()
                .navigationDestination(for: BrowseRoute.self) { route in
                    BrowseDestination(route: route)
                }
                .settingsToolbar()
        }
        .environment(\.openRoute) { route in
            stack.routes.append(route)
        }
    }
}

extension View {
    /// The Settings button every tab's root page carries.
    func settingsToolbar() -> some View {
        modifier(SettingsToolbar())
    }
}

private struct SettingsToolbar: ViewModifier {
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Settings", systemImage: "gearshape", action: openSettings)
                    .accessibilityIdentifier("settings.open")
            }
        }
    }
}

/// The big art, then the title, its details and Play / Shuffle, left-aligned over a page's tracks. With an
/// `identity` the art may be Spotify's, and then a link under it says so.
struct PageHeader: View {
    let artwork: URL?
    var identity: ArtworkIdentity?
    let title: String
    var subtitle: String?
    var detail: String?
    var isCircle = false
    var tracks: [Track]
    /// Set on playlist pages: "Download to Android" for the page's songs, under Play and Shuffle.
    var downloadKey: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            // Compact enough that the first songs show above the player on a small phone.
            ArtworkView(url: artwork, identity: identity, cornerRadius: ReefTheme.Radius.cover, isCircle: isCircle,
                        provenance: $artworkMatch)
                .frame(maxWidth: typeSize.isAccessibilitySize ? 160 : 200)
                .shadow(color: .black.opacity(0.12), radius: 12, y: 6)
                .frame(maxWidth: .infinity)
            if let artworkMatch {
                SpotifyArtworkLink(match: artworkMatch)
                    .frame(maxWidth: .infinity)
                    .padding(.top, -ReefTheme.Gap.sm)
            }
            Text(title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("page.title")
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.headline)
                    .foregroundStyle(ReefTheme.accent)
            }
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
            }
            PlayShuffleButtons(tracks: tracks)
                .padding(.top, ReefTheme.Gap.xs)
            if let downloadKey {
                DownloadAllButton(tracks: tracks, key: downloadKey)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: ReefTheme.Gap.sm, leading: 4, bottom: ReefTheme.Gap.sm, trailing: 4))
    }
}

/// Loading, failed (with Retry) or the page itself.
struct PageStateView<Page: Equatable & Sendable, Content: View>: View {
    let state: LoadState<Page>
    let failureTitle: String
    let retry: () -> Void
    @ViewBuilder let content: (Page) -> Content

    var body: some View {
        Group {
            switch state {
            case .idle, .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                LoadFailedView(title: failureTitle, message: message, retry: retry)
            case .loaded(let page):
                content(page)
            }
        }
        .background(ReefTheme.canvas.ignoresSafeArea())
    }
}
