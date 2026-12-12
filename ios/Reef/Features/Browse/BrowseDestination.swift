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
                    .tint(.primary)
                    .accessibilityIdentifier("settings.open")
            }
        }
    }
}

/// The art beside the title, who it's by and its details (over them at accessibility text sizes), then Play / Shuffle:
/// short enough that a page leads with its tracks. With an `identity` the art may be Spotify's, and then a link
/// under it says so.
struct PageHeader: View {
    /// The art's side on the widest page: what a row that opens a page loads ahead for.
    static let maxArtSide: CGFloat = 132

    let artwork: URL?
    var identity: ArtworkIdentity?
    var artist: ArtistReference?
    let title: String
    var subtitle: String?
    /// The artists `subtitle` names that have a page: it opens it, or lists them when there are several.
    var credits: [ArtistCredit] = []
    var detail: String?
    var isCircle = false
    var tracks: [Track]
    /// Set on playlist pages: "Download to Android" for the page's songs, under Play and Shuffle.
    var downloadKey: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openRoute) private var openRoute
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: ReefTheme.Gap.md))
                : AnyLayout(HStackLayout(spacing: ReefTheme.Gap.md))
            layout {
                ArtworkView(url: artwork, identity: identity, artist: artist, cornerRadius: ReefTheme.Radius.cover,
                            isCircle: isCircle, provenance: $artworkMatch)
                    // A bit over a quarter of the page's width, between a thumbnail and a poster.
                    .containerRelativeFrame(.horizontal) { width, _ in min(max(width * 0.28, 96), Self.maxArtSide) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("page.title")
                    if let subtitle, !subtitle.isEmpty {
                        credit(subtitle)
                    }
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let artworkMatch {
                SpotifyArtworkLink(match: artworkMatch)
                    .padding(.vertical, -ReefTheme.Gap.sm)
            }
            PlayShuffleButtons(tracks: tracks)
            if let downloadKey {
                DownloadAllButton(tracks: tracks, key: downloadKey)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowSeparator(.hidden)
        .reefRow()
    }

    /// A playlist's details: how many songs, then what its maker says about it.
    static func songs(_ count: Int, _ description: String?) -> String {
        let songs = count == 1 ? "1 song" : "\(count) songs"
        guard let description, !description.isEmpty else { return songs }
        return "\(songs) · \(description)"
    }

    /// Who the page is by: plain words, a button to the artist's page, or a menu of them.
    @ViewBuilder
    private func credit(_ name: String) -> some View {
        let linked = credits.filter { $0.id != nil }
        if let artist = linked.first, let id = artist.id, linked.count == 1 {
            Button {
                openRoute(.artist(id))
            } label: {
                creditLabel(name, systemImage: "chevron.forward")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            .accessibilityHint("Opens \(artist.name)")
        } else if !linked.isEmpty {
            Menu {
                ForEach(linked, id: \.self) { artist in
                    Button(artist.name) {
                        if let id = artist.id { openRoute(.artist(id)) }
                    }
                }
            } label: {
                creditLabel(name, systemImage: "chevron.up.chevron.down")
            }
            .accessibilityLabel(name)
            .accessibilityHint("Lists the artists")
        } else {
            Text(name)
                .font(.body)
                .foregroundStyle(.secondary)
        }
    }

    private func creditLabel(_ name: String, systemImage: String) -> some View {
        HStack(spacing: ReefTheme.Gap.xs) {
            Text(name)
                .font(.body.weight(.medium))
                .lineLimit(2)
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(ReefTheme.accent)
        .frame(minHeight: ReefTheme.minTap)
        .contentShape(Rectangle())
        // The 44 pt target reaches into the lines around it.
        .padding(.vertical, -ReefTheme.Gap.sm)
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
