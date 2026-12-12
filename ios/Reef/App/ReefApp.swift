import SwiftUI

@main
struct ReefApp: App {
    /// Created once for the app's lifetime; the player and the library live here, not in any tab or sheet.
    @State private var dependencies = AppDependencies()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(onServerChange: dependencies.serverDidChange)
                .environment(dependencies.playback)
                .environment(dependencies.lyrics)
                .environment(dependencies.settings)
                .environment(dependencies.library)
                .environment(dependencies.playlists)
                .environment(dependencies.jobs)
                .environment(dependencies.sources)
                .environment(dependencies.connections)
                .environment(dependencies.searchHistory)
                .environment(\.artworkLoader, dependencies.artwork)
                .environment(\.artworkResolver, dependencies.spotifyArtwork)
                .environment(\.artistPhotos, dependencies.artistPhotos)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                dependencies.didBecomeActive()
                Task { await dependencies.refreshPlaybackPolicy() }
            case .background:
                dependencies.didEnterBackground()
            default:
                break
            }
        }
    }
}
