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
                .clearsBottomBars()
                .navigationDestination(for: BrowseRoute.self) { route in
                    BrowseDestination(route: route)
                        .clearsBottomBars()
                }
        }
        .environment(\.openRoute) { route in
            stack.routes.append(route)
        }
    }
}

/// A page of songs under a header in its cover's colour, which fades to charcoal by the header's foot. The bar over it
/// stays empty until the header has scrolled away; then it names the page.
struct TintedPage<Header: View, Rows: View>: View {
    let title: String
    let tint: ArtworkTint?
    /// The header's picture starts at the very top of the screen, behind the clock (artists).
    var bleedsToTop = false
    @ViewBuilder let header: () -> Header
    @ViewBuilder let rows: () -> Rows
    @State private var headerHeight: CGFloat = 320
    @State private var showsTitle = false

    var body: some View {
        List {
            header()
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }
                .reefHeaderRow()
                .listRowInsets(.horizontal, bleedsToTop ? 0 : nil)
            rows()
        }
        .reefList(tint: bleedsToTop ? nil : tint, fade: headerHeight)
        .ignoresSafeArea(.container, edges: bleedsToTop ? .top : [])
        // The system's shade under the bar is for rows, not for the picture a page opens with.
        .scrollEdgeEffectHidden(!showsTitle, for: .top)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > max(headerHeight - 110, 80)
        } action: { _, isPast in
            withAnimation(.easeOut(duration: 0.2)) { showsTitle = isPast }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(title)
                    .font(.callout.bold())
                    .lineLimit(1)
                    .opacity(showsTitle ? 1 : 0)
                    .accessibilityHidden(!showsTitle)
            }
        }
    }
}

/// What a page's songs can all do at once: round, quiet actions first, then Shuffle and the red Play at the end.
struct PageActions<Utilities: View>: View {
    @Environment(PlaybackController.self) private var playback
    let tracks: [Track]
    @ViewBuilder let utilities: () -> Utilities

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                utilities()
            }
            .font(.title2)
            .foregroundStyle(ReefTheme.muted)
            .buttonStyle(.reefIcon)
            // The first glyph, not its 44 pt frame, starts at the page's edge.
            .padding(.leading, -10)
            Spacer(minLength: ReefTheme.Gap.sm)
            Button("Shuffle", systemImage: "shuffle") {
                guard let start = tracks.indices.randomElement() else { return }
                playback.setShuffle(true)
                playback.play(tracks, startingAt: start)
            }
            .labelStyle(.iconOnly)
            .font(.title2.weight(.semibold))
            .foregroundStyle(.white)
            .buttonStyle(.reefIcon(width: 52, height: 48))
            .disabled(tracks.isEmpty)
            .accessibilityIdentifier("page.shuffle")
            Button("Play", systemImage: "play.fill") {
                playback.play(tracks, startingAt: 0)
            }
            .labelStyle(.iconOnly)
            .font(.title3)
            .foregroundStyle(.white)
            .buttonStyle(.reefIcon(width: 48, height: 48))
            .background(ReefTheme.accent, in: Circle())
            .disabled(tracks.isEmpty)
            .accessibilityIdentifier("page.play")
        }
    }
}

/// What a page's "More" offers for all its songs.
struct PageSongActions: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(\.addToPlaylist) private var addToPlaylist
    let tracks: [Track]

    var body: some View {
        let playable = tracks.filter { !$0.isPlaceholder }
        Section {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                playback.playNext(tracks)
            }
            Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
                playback.addToQueue(tracks)
            }
            Button("Add All to Playlist…", systemImage: "text.badge.plus") {
                addToPlaylist(playable)
            }
            .disabled(playable.isEmpty)
        }
        .disabled(tracks.isEmpty)
    }
}

/// The three dots of a page's actions.
struct PageMenu<Content: View>: View {
    var identifier = "page.more"
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu {
            content()
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3.weight(.semibold))
                .frame(minWidth: ReefTheme.minTap, minHeight: ReefTheme.minTap)
                .contentShape(Rectangle())
        }
        .tint(ReefTheme.muted)
        .accessibilityLabel("More")
        .accessibilityIdentifier(identifier)
    }
}

/// The header of a list of songs: a playlist's cover beside its name, an album's centred over it, or a collection's mark.
/// Then its details and what its songs can do. With an `identity` the art may be Spotify's, and then a link under it says
/// so. Long names wrap.
struct PageHeader<Utilities: View>: View {
    enum Art {
        case cover(URL?, identity: ArtworkIdentity? = nil)
        case collection(CollectionArt.Kind)
    }

    let art: Art
    /// The cover over the name, large (albums), instead of beside it.
    var isCentered = false
    let title: String
    var subtitle: String?
    /// The artists `subtitle` names that have a page: it opens it, or lists them when there are several.
    var credits: [ArtistCredit] = []
    var detail: String?
    let tracks: [Track]
    /// Set on playlist pages: where the page's songs stand on Android.
    var downloadKey: String?
    var tint: Binding<ArtworkTint?>?
    @ViewBuilder let utilities: () -> Utilities
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openRoute) private var openRoute
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            if isCentered || typeSize.isAccessibilitySize {
                VStack(spacing: 0) {
                    picture
                        .containerRelativeFrame(.horizontal) { width, _ in min(width * 0.56, PageArt.maxSide) }
                        .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
                    if let artworkMatch {
                        SpotifyArtworkLink(match: artworkMatch)
                    }
                }
                .frame(maxWidth: .infinity)
                words
            } else {
                HStack(spacing: ReefTheme.Gap.lg) {
                    picture
                        .containerRelativeFrame(.horizontal) { width, _ in min(max(width * 0.29, 96), 132) }
                    words
                }
                if let artworkMatch {
                    SpotifyArtworkLink(match: artworkMatch)
                        .padding(.vertical, -ReefTheme.Gap.sm)
                }
            }
            if detail?.isEmpty == false || downloadKey != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                    }
                    if let downloadKey {
                        DownloadAllStatus(tracks: tracks, key: downloadKey)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.75))
            }
            PageActions(tracks: tracks, utilities: utilities)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, ReefTheme.Gap.sm)
        .padding(.bottom, ReefTheme.Gap.md)
    }

    @ViewBuilder
    private var picture: some View {
        switch art {
        case .cover(let url, let identity):
            ArtworkView(url: url, identity: identity, cornerRadius: ReefTheme.Radius.cover, provenance: $artworkMatch,
                        tint: tint)
        case .collection(let kind):
            CollectionArt(kind: kind)
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("page.title")
            if let subtitle, !subtitle.isEmpty {
                credit(subtitle)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                .font(.footnote.bold())
        }
    }

    private func creditLabel(_ name: String, systemImage: String) -> some View {
        HStack(spacing: ReefTheme.Gap.xs) {
            Text(name)
                .font(.footnote.bold())
                .lineLimit(2)
            Image(systemName: systemImage)
                .font(.caption2.weight(.bold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(.white)
        .frame(minHeight: ReefTheme.minTap)
        .contentShape(Rectangle())
        // The 44 pt target reaches into the lines around it.
        .padding(.vertical, -10)
    }
}

/// Sizes and words shared by the pages' headers.
enum PageArt {
    /// The art's side on the widest page: what a row that opens a page loads ahead for.
    static let maxSide: CGFloat = 240

    /// A playlist's details: how many songs, then what its maker says about it.
    static func songs(_ count: Int, _ description: String?) -> String {
        let songs = count == 1 ? "1 song" : "\(count) songs"
        guard let description, !description.isEmpty else { return songs }
        return "\(songs) · \(description)"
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
