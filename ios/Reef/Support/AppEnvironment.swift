import SwiftUI

extension EnvironmentValues {
    /// The app's artwork loader; views without one show placeholders.
    @Entry var artworkLoader: ArtworkLoader?
    /// Which Spotify art the server vouches for; views without one keep the server's covers.
    @Entry var artworkResolver: SpotifyArtworkResolver?
    /// Pushes a page onto the current tab's navigation stack.
    @Entry var openRoute: @MainActor (BrowseRoute) -> Void = { _ in }
    /// Asks which local playlist to add these tracks to (a sheet over the whole app).
    @Entry var addToPlaylist: @MainActor ([Track]) -> Void = { _ in }
    /// Opens Settings (a sheet over the whole app).
    @Entry var openSettings: @MainActor () -> Void = {}
}
