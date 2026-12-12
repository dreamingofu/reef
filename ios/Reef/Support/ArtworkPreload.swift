import Foundation

/// Art that will probably show next: the following rows of a list, the page a row opens, the player. Loaded through the
/// same loader and resolver as everything else, as guesses: after every view's own art, one at a time per caller, and
/// not at all once the caller left.
struct ArtworkPreload: Hashable, Sendable {
    /// How far ahead a list looks.
    static let rowCount = 6
    /// The same for a sideways shelf of large covers.
    static let cardCount = 3

    let url: URL?
    var identity: ArtworkIdentity?
    var artist: ArtistReference?
    /// Its decode size when it isn't the caller's own.
    var pixels: Int?

    /// Loads what a fresh view of each item would show: the artist's photo, else Spotify's art when there is a match,
    /// else the cover. Never both, so a guess costs one download.
    @MainActor
    static func run(_ items: [ArtworkPreload], pixels: Int, loader: ArtworkLoader, resolver: SpotifyArtworkResolver?,
                    photos: ArtistPhotos?) async {
        let epoch = loader.epoch
        for item in items {
            guard !Task.isCancelled, loader.epoch == epoch else { return }
            let pixels = item.pixels ?? pixels
            let photo = item.artist.flatMap { photos?.photo(of: $0, offered: item.url) }
            if photo == nil, let identity = item.identity, let resolver, resolver.available(),
               case .match(let match) = await resolver.lookup(identity, priority: .speculative),
               !Task.isCancelled, loader.epoch == epoch,
               await loader.image(for: match.imageURL, pixels: pixels, priority: .speculative) != nil {
                continue
            }
            guard !Task.isCancelled, loader.epoch == epoch, let url = photo ?? item.url else { continue }
            _ = await loader.image(for: url, pixels: pixels, priority: .speculative)
        }
    }
}

extension Array {
    /// The elements after `index`, as many as a list loads ahead.
    func following(_ index: Int, limit: Int = ArtworkPreload.rowCount) -> ArraySlice<Element> {
        self[Swift.min(index + 1, count)...].prefix(limit)
    }
}
