/// A page a tab's navigation stack can show. Only routes the server has a page for exist.
enum BrowseRoute: Hashable, Sendable {
    case album(String)
    case artist(String)
    /// A YouTube Music playlist (`/api/playlist/<id>`).
    case remotePlaylist(String)
    case mood(params: String, title: String)
    /// Songs found by a plain search (a top artist without a page, a mood tile without one).
    case search(String)
    /// A local playlist (`/api/playlists/<id>`).
    case localPlaylist(String)
    case kept
    case liked
    /// What was played lately, as Home's Recents shows it (already without what the listener hid).
    case recents([Track])
}
