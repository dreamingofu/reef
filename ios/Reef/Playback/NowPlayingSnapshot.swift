import Foundation

/// What the lock screen, Control Center and remote commands should show for the current track.
struct NowPlayingSnapshot: Equatable, Sendable {
    /// Edge in pixels of the cover the lock screen gets (`/api/art/<id>?size=`).
    static let artworkSize = 600

    let title: String
    let artist: String
    let album: String?
    /// The canonical track's cover through Reef (never the library copy's stream id, never another host).
    let artworkURL: URL?
    /// The track as metadata, for its Spotify art (shown instead of `artworkURL` only once it has loaded).
    var artworkIdentity: ArtworkIdentity? = nil
    /// Finite seconds, or nil while unknown.
    let duration: Double?
    let elapsed: Double
    /// 1 while audio plays, 0 otherwise.
    let rate: Double
    let hasPrevious: Bool
    let hasNext: Bool
    /// The scrubber works (the length is known).
    let canSeek: Bool
}
