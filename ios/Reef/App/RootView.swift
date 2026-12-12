import SwiftUI

struct RootView: View {
    @Environment(ServerSettings.self) private var settings
    let onServerChange: () -> Void
    @State private var navigation = AppNavigation()
    /// Search's query, results and suggestions, kept here so they outlast tab switches.
    @State private var search = SearchModel()
    @State private var sheet: RootSheet?

    var body: some View {
        TabView(selection: Binding(get: { navigation.selection }, set: { navigation.select($0) })) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                BrowseStack { HomeView() }
                    .reefTabPage()
            }
            Tab("Library", systemImage: "square.stack", value: AppTab.library) {
                BrowseStack { LibraryView() }
                    .reefTabPage()
            }
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
                BrowseStack(path: navigation.searchPath) { SearchView(model: search, entry: navigation.searchEntry) }
                    .reefTabPage()
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                SettingsView(onServerChange: onServerChange, presentation: .tab)
                    .reefTabPage()
            }
        }
        // Another server's pages make no sense: each tab starts over (the player is the app's, not a tab's).
        .id(settings.address)
        .onChange(of: settings.address) {
            // Like the other tabs' own paths, Search's pages, picked source and results belong to the old server.
            navigation.searchPath.routes = []
            search.reset()
        }
        .tabViewBottomAccessory {
            MiniPlayerView(openNowPlaying: { sheet = .nowPlaying })
        }
        .tint(ReefTheme.tabAccent)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .nowPlaying:
                NowPlayingView()
                    .keptDeletionDialog()
                    .storeAlerts()
            case .settings:
                SettingsView(onServerChange: onServerChange, presentation: .sheet)
            case .addToPlaylist(let tracks):
                AddToPlaylistSheet(tracks: tracks.tracks)
            }
        }
        .environment(\.openSettings) { sheet = .settings }
        .environment(\.addToPlaylist) { tracks in sheet = .addToPlaylist(TrackSelection(tracks: tracks)) }
        .environment(\.openSearch) { navigation.openSearch() }
        .environment(\.openNowPlaying) { sheet = .nowPlaying }
        .tint(ReefTheme.accent)
        .keptDeletionDialog()
        .storeAlerts()
        // Reef is dark whatever the system appearance is, its sheets and alerts included.
        .preferredColorScheme(.dark)
    }
}

extension EnvironmentValues {
    /// Switches to the Search tab with its field focused.
    @Entry var openSearch: @MainActor () -> Void = {}
    /// Opens the full player (a sheet over the whole app).
    @Entry var openNowPlaying: @MainActor () -> Void = {}
}

/// Which tab shows, and how Search is entered: every entry returns it to its first page with its query and results
/// kept, and only Home's search pill gives its field the keyboard (the tab bar never does).
@MainActor
@Observable
final class AppNavigation {
    private(set) var selection = AppTab.home
    /// Search's pages.
    let searchPath = BrowsePath()
    let searchEntry = SearchEntry()

    /// The tab bar's pick.
    func select(_ tab: AppTab) {
        move(to: tab, focusingSearch: false)
    }

    /// Home's search pill: Search, its field focused.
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

    var id: String {
        switch self {
        case .nowPlaying: "nowPlaying"
        case .settings: "settings"
        case .addToPlaylist(let selection): "add-\(selection.id)"
        }
    }
}

struct TrackSelection: Identifiable {
    let id = UUID()
    let tracks: [Track]
}
