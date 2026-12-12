import MediaPlayer
import Observation
import UIKit

/// Lock screen / Control Center metadata via `MPNowPlayingInfoCenter`, plus which commands are available. The
/// cover comes in later, through the app's `ArtworkLoader` (same transport, cache and hosts as every other cover).
@MainActor
final class SystemNowPlaying: NowPlayingPublishing {
    private let artwork: NowPlayingArtwork?
    private var latest: NowPlayingSnapshot?

    init(artwork: ArtworkLoader? = nil, spotifyArtwork: SpotifyArtworkResolver? = nil) {
        self.artwork = artwork.map { NowPlayingArtwork(loader: $0, resolver: spotifyArtwork) }
        if let spotifyArtwork {
            followSpotifyEpoch(of: spotifyArtwork)
        }
    }

    /// Spotify art that stops counting (switched off, server changed) leaves the lock screen at once, not at the
    /// next playback change: the snapshot showing is published again, which reloads its cover.
    private func followSpotifyEpoch(of resolver: SpotifyArtworkResolver) {
        withObservationTracking {
            _ = resolver.epoch
        } onChange: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let latest {
                    publish(latest)
                }
                followSpotifyEpoch(of: resolver)
            }
        }
    }

    func publish(_ snapshot: NowPlayingSnapshot?) {
        latest = snapshot
        let image = artwork?.show(snapshot?.artworkURL, identity: snapshot?.artworkIdentity) { [weak self] in
            // The cover of the track still showing arrived: publish again with it.
            guard let self, let latest = self.latest else { return }
            self.apply(latest, image: $0)
        }
        apply(snapshot, image: image)
    }

    private func apply(_ snapshot: NowPlayingSnapshot?, image: UIImage?) {
        let center = MPNowPlayingInfoCenter.default()
        let commands = MPRemoteCommandCenter.shared()
        guard let snapshot else {
            center.nowPlayingInfo = nil
            commands.nextTrackCommand.isEnabled = false
            commands.previousTrackCommand.isEnabled = false
            commands.changePlaybackPositionCommand.isEnabled = false
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: snapshot.title,
            MPMediaItemPropertyArtist: snapshot.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let album = snapshot.album {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        if let duration = snapshot.duration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let image {
            info[MPMediaItemPropertyArtwork] = Self.mediaArtwork(image)
        }
        center.nowPlayingInfo = info
        commands.nextTrackCommand.isEnabled = snapshot.hasNext
        commands.previousTrackCommand.isEnabled = snapshot.hasPrevious
        commands.changePlaybackPositionCommand.isEnabled = snapshot.canSeek
    }

    /// Built outside the main actor: MediaPlayer calls the request handler on its own queue.
    nonisolated private static func mediaArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }
}

/// The lock-screen cover for the URL showing now. A cover that arrives after the track changed (or after the
/// server changed, which changes the URL and the loader's epoch) is dropped; a cached cover shows at once.
///
/// With the track's identity and a resolver, Spotify's art of the same song may show instead, chosen once per track as
/// in every other view (`ArtworkRace`): a cover already on the lock screen is not replaced. The same guards hold plus
/// the resolver's epoch: Spotify switched off or the server changed brings the cover back.
@MainActor
final class NowPlayingArtwork {
    /// The decode size for the lock screen and Control Center (the cover is asked for at 600 px).
    static let pixels = NowPlayingSnapshot.artworkSize

    private let loader: ArtworkLoader
    private let resolver: SpotifyArtworkResolver?
    private(set) var url: URL?
    private(set) var identity: ArtworkIdentity?
    private(set) var image: UIImage?
    /// The Spotify match `image` is, only while it is.
    private(set) var match: SpotifyArtworkMatch?
    private var epoch: Int
    private var spotifyEpoch: Int
    private var task: Task<Void, Never>?

    init(loader: ArtworkLoader, resolver: SpotifyArtworkResolver? = nil) {
        self.loader = loader
        self.resolver = resolver
        epoch = loader.epoch
        spotifyEpoch = resolver?.epoch ?? 0
    }

    /// The image to show for `url` now (nil while it loads); `onLoad` gets a later image if it is still current then.
    func show(_ url: URL?, identity: ArtworkIdentity? = nil,
              onLoad: @escaping @MainActor (UIImage) -> Void) -> UIImage? {
        let resolver = identity == nil ? nil : resolver.flatMap { $0.available() ? $0 : nil }
        let identity = resolver == nil ? nil : identity
        let currentSpotifyEpoch = resolver?.epoch ?? 0
        guard url != self.url || identity != self.identity || epoch != loader.epoch
                || currentSpotifyEpoch != spotifyEpoch
        else { return image }
        task?.cancel()
        task = nil
        self.url = url
        self.identity = identity
        epoch = loader.epoch
        spotifyEpoch = currentSpotifyEpoch
        match = nil
        if let identity, let resolver, let known = resolver.cached(identity),
           let cached = loader.cached(known.imageURL, pixels: Self.pixels) {
            image = cached
            match = known
            return image
        }
        image = url.flatMap { loader.cached($0, pixels: Self.pixels) }
        let showsCover = image != nil
        guard !showsCover || identity != nil, url != nil || identity != nil else { return image }
        let epoch = epoch
        let spotifyEpoch = spotifyEpoch
        task = Task { [weak self, loader] in
            if showsCover, let identity, let resolver {
                // Ready for the next time this song plays.
                _ = await ArtworkRace.preferred(identity, loader: loader, resolver: resolver, pixels: Self.pixels) {
                    .speculative
                }
            } else {
                await ArtworkRace.run(cover: ArtworkCover(url: url), identity: identity, loader: loader,
                                      resolver: resolver, pixels: Self.pixels) { winner in
                    guard let self, !Task.isCancelled, self.url == url, self.identity == identity,
                          self.epoch == epoch, loader.epoch == epoch
                    else { return }
                    switch winner {
                    case .cover(let loaded, _):
                        self.image = loaded
                        onLoad(loaded)
                    case .spotify(let match, let loaded):
                        guard let resolver, resolver.epoch == spotifyEpoch, resolver.isAvailable else { return }
                        self.image = loaded
                        self.match = match
                        onLoad(loaded)
                    }
                }
            }
            if let self, !Task.isCancelled, self.url == url, self.identity == identity {
                self.task = nil
            }
        }
        return image
    }
}
