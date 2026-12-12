import SwiftUI

struct RootView: View {
    @Environment(ServerSettings.self) private var settings
    let onServerChange: () -> Void
    @State private var navigation = AppNavigation()
    /// Search's query, results and suggestions, kept here so they outlast tab switches.
    @State private var search = SearchModel()
    /// Home's shelves, which Search's browse tiles come from too.
    @State private var home = HomeModel()
    @State private var sheet: RootSheet?
    @State private var barsHeight: CGFloat = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            pages
                .environment(\.bottomBarsHeight, barsHeight)
            BottomBars(navigation: navigation, openNowPlaying: { sheet = .nowPlaying }, create: { sheet = .newPlaylist })
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { barsHeight = $0 }
                .frame(maxHeight: .infinity, alignment: .bottom)
                // The keyboard covers the bars instead of carrying them up.
                .ignoresSafeArea(.keyboard, edges: .bottom)
        }
        .background(ReefTheme.canvas.ignoresSafeArea())
        // Home's shelves, for Search's tiles too, whichever tab is open.
        .task(id: settings.address) { home.refresh(using: settings.api) }
        .onChange(of: settings.address) {
            // Every page, and Search's picked source and results, belong to the old server.
            navigation.reset()
            search.reset()
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .nowPlaying:
                NowPlayingView()
                    .keptDeletionDialog()
                    .storeAlerts()
                    // A page asked for from the player opens on the tab under it.
                    .environment(\.openRoute) { route in
                        self.sheet = nil
                        navigation.open(route)
                    }
            case .settings:
                SettingsView(onServerChange: onServerChange)
            case .addToPlaylist(let tracks):
                AddToPlaylistSheet(tracks: tracks.tracks)
            case .newPlaylist:
                NewPlaylistSheet { id in
                    // Only from the sheet itself: a page never opens over whatever the listener went on to.
                    guard case .newPlaylist = self.sheet else { return }
                    self.sheet = nil
                    navigation.openPlaylist(id)
                }
            }
        }
        .environment(\.openSettings) { sheet = .settings }
        .environment(\.addToPlaylist) { tracks in sheet = .addToPlaylist(TrackSelection(tracks: tracks)) }
        .environment(\.createPlaylist) { sheet = .newPlaylist }
        .environment(\.openSearch) { navigation.openSearch() }
        .environment(\.openNowPlaying) { sheet = .nowPlaying }
        .tint(ReefTheme.accent)
        .keptDeletionDialog()
        // A sheet shows its own: an alert from under it would take the sheet down with it.
        .storeAlerts(isFrontmost: sheet == nil)
        // Reef is dark whatever the system appearance is, its sheets and alerts included.
        .preferredColorScheme(.dark)
    }

    /// The system's tab view keeps each page's stack, scroll position and lifecycle; its own floating bar stays hidden
    /// under Reef's flat strip.
    private var pages: some View {
        TabView(selection: Binding(get: { navigation.selection }, set: { navigation.select($0) })) {
            Tab(value: AppTab.home) {
                BrowseStack(path: navigation.homePath) { HomeView(model: home) }
                    .toolbarVisibility(.hidden, for: .tabBar)
            }
            Tab(value: AppTab.search) {
                BrowseStack(path: navigation.searchPath) {
                    SearchView(model: search, entry: navigation.searchEntry, home: home)
                }
                .toolbarVisibility(.hidden, for: .tabBar)
            }
            Tab(value: AppTab.library) {
                BrowseStack(path: navigation.libraryPath) { LibraryView() }
                    .toolbarVisibility(.hidden, for: .tabBar)
            }
        }
        // Another server's pages make no sense: each tab starts over (the player is the app's, not a tab's).
        .id(settings.address)
    }
}

extension EnvironmentValues {
    /// Switches to the Search tab with its field focused.
    @Entry var openSearch: @MainActor () -> Void = {}
    /// Opens the full player (a sheet over the whole app).
    @Entry var openNowPlaying: @MainActor () -> Void = {}
    /// Opens the sheet that names a new playlist.
    @Entry var createPlaylist: @MainActor () -> Void = {}
}

/// Which tab shows, and how Search is entered: every entry returns it to its first page with its query and results
/// kept, and only Home's search button gives its field the keyboard (the strip never does). Each tab keeps its own pages;
/// tapping the tab the listener is on goes back to its first.
@MainActor
@Observable
final class AppNavigation {
    private(set) var selection = AppTab.home
    let homePath = BrowsePath()
    let searchPath = BrowsePath()
    let libraryPath = BrowsePath()
    let searchEntry = SearchEntry()

    /// The strip's pick.
    func select(_ tab: AppTab) {
        if tab == selection {
            path(of: tab).routes = []
        }
        move(to: tab, focusingSearch: false)
    }

    /// Pushes a page on the tab the listener is on.
    func open(_ route: BrowseRoute) {
        path(of: selection).routes.append(route)
    }

    /// A playlist just made: its page, in Your Library.
    func openPlaylist(_ id: String) {
        libraryPath.routes = [.localPlaylist(id)]
        move(to: .library, focusingSearch: false)
    }

    /// Another server: no page of the old one stays open.
    func reset() {
        for path in [homePath, searchPath, libraryPath] {
            path.routes = []
        }
    }

    private func path(of tab: AppTab) -> BrowsePath {
        switch tab {
        case .home: homePath
        case .search: searchPath
        case .library: libraryPath
        }
    }

    /// Home's search button: Search, its field focused.
    func openSearch() {
        move(to: .search, focusingSearch: true)
    }

    private func move(to tab: AppTab, focusingSearch: Bool) {
        if tab == .search {
            searchPath.routes = []
            searchEntry.enter(focusing: focusingSearch)
        } else if selection == .search {
            searchEntry.leave()
        }
        selection = tab
    }
}

/// Entries into (and exits from) the Search tab, for its field: an object, so a tab whose content TabView keeps still
/// sees each one.
@MainActor
@Observable
final class SearchEntry {
    /// Bumped by every entry and exit.
    private(set) var count = 0
    /// Whether the latest one gives the field the keyboard.
    private(set) var focuses = false
    @ObservationIgnored private var applied = 0

    func enter(focusing: Bool) {
        count += 1
        focuses = focusing
    }

    func leave() {
        count += 1
        focuses = false
    }

    /// The latest entry's focus, once: nil when it was already taken (Search's first page appearing again after a
    /// pushed page never refocuses the field).
    func takeFocus() -> Bool? {
        guard applied != count else { return nil }
        applied = count
        return focuses
    }
}

/// The sheets over the whole app (one at a time).
enum RootSheet: Identifiable {
    case nowPlaying
    case settings
    case addToPlaylist(TrackSelection)
    case newPlaylist

    var id: String {
        switch self {
        case .nowPlaying: "nowPlaying"
        case .settings: "settings"
        case .addToPlaylist(let selection): "add-\(selection.id)"
        case .newPlaylist: "newPlaylist"
        }
    }
}

struct TrackSelection: Identifiable {
    let id = UUID()
    let tracks: [Track]
}
