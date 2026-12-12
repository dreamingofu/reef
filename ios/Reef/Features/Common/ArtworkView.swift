import SwiftUI

/// Cover art from the server (or a remote thumbnail), over a placeholder that stays when there is none.
/// Decorative: the row or card it sits in says what it is.
///
/// With an `identity` (a song, album or artist named by its metadata) it also asks for Spotify's art of exactly
/// that and shows it in place of the server's cover once the image has actually loaded; until then, and whenever
/// there is no confident match, the server's cover stays. `provenance` receives the Spotify match while (and only
/// while) its image is the one showing, so the surrounding view can say where the art is from.
struct ArtworkView: View {
    let url: URL?
    var identity: ArtworkIdentity?
    var cornerRadius: CGFloat = ReefTheme.Radius.thumb
    var isCircle = false
    var provenance: Binding<SpotifyArtworkMatch?>?
    @Environment(\.artworkLoader) private var loader
    @Environment(\.artworkResolver) private var resolver
    @Environment(\.displayScale) private var displayScale
    @State private var slot = ArtworkSlot()
    /// The decode size this view needs (its side in pixels, stepped); 0 until it has been laid out.
    @State private var pixels = 0

    init(url: URL?, identity: ArtworkIdentity? = nil, cornerRadius: CGFloat = ReefTheme.Radius.thumb,
         isCircle: Bool = false, provenance: Binding<SpotifyArtworkMatch?>? = nil) {
        self.url = url
        self.identity = identity
        self.cornerRadius = cornerRadius
        self.isCircle = isCircle
        self.provenance = provenance
    }

    var body: some View {
        Rectangle()
            .fill(ReefTheme.fill)
            .overlay {
                if let image = slot.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "music.note")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .onGeometryChange(for: Int.self) { [displayScale] proxy in
                ArtworkPixels.bucket(side: min(proxy.size.width, proxy.size.height), scale: displayScale)
            } action: { newValue in
                pixels = newValue
            }
            .clipShape(isCircle ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: cornerRadius)))
            .accessibilityHidden(true)
            .task(id: ArtworkRequest(url: url, identity: identity, pixels: pixels, epoch: loader?.epoch ?? 0,
                                     spotifyEpoch: identity == nil ? 0 : resolver?.epoch ?? 0)) {
                guard pixels > 0 else { return }
                await slot.show(url, identity: identity, using: loader, resolver: resolver, pixels: pixels)
            }
            .onChange(of: slot.match, initial: true) { _, match in
                if let provenance, provenance.wrappedValue != match {
                    provenance.wrappedValue = match
                }
            }
    }
}

/// What an artwork view loads: a new URL, identity, size step, server epoch or Spotify epoch starts over.
private struct ArtworkRequest: Equatable {
    let url: URL?
    let identity: ArtworkIdentity?
    let pixels: Int
    let epoch: Int
    let spotifyEpoch: Int
}

/// The image one artwork view shows. Only the latest `show` publishes: SwiftUI cancels the task of a replaced URL,
/// but the shared load it awaits keeps running (other views may want it), so an old answer must not land here; nor
/// may one that arrives after the server changed (the loader's epoch moved on), even for the same URL.
///
/// With an identity the server's cover and the Spotify art load side by side: whichever is ready first shows, a
/// late server cover never replaces Spotify art, and Spotify art shows only once its image decoded, for the same
/// request, loader epoch and resolver epoch it started in. A miss or a failure leaves the server's cover.
@MainActor
@Observable
final class ArtworkSlot {
    private(set) var image: UIImage?
    /// The Spotify match `image` is, only while it is.
    private(set) var match: SpotifyArtworkMatch?
    @ObservationIgnored private var request = 0
    /// What `image` is: a new size of the same cover keeps it showing until the new one is ready.
    @ObservationIgnored private var shown: Shown?

    private enum Shown: Equatable {
        case cover(url: URL, epoch: Int)
        case spotify(identity: ArtworkIdentity, epoch: Int, spotifyEpoch: Int)
    }

    func show(_ url: URL?, identity: ArtworkIdentity? = nil, using loader: ArtworkLoader?,
              resolver: SpotifyArtworkResolver? = nil, pixels: Int = ArtworkPixels.standard) async {
        // A task already cancelled (its view moved on) neither counts as the latest request nor publishes.
        guard !Task.isCancelled else { return }
        request += 1
        let current = request
        let resolver = identity == nil ? nil : resolver.flatMap { $0.available() ? $0 : nil }
        guard let loader, url != nil || resolver != nil else {
            publish(nil, shown: nil)
            return
        }
        let epoch = loader.epoch
        let spotifyEpoch = resolver?.epoch ?? 0
        let identity = resolver == nil ? nil : identity
        // Spotify art already known and decoded: at once, with no detour through the server's cover.
        if let identity, let resolver, let match = resolver.cached(identity),
           let cached = loader.cached(match.imageURL, pixels: pixels) {
            publish(cached, match: match, shown: .spotify(identity: identity, epoch: epoch, spotifyEpoch: spotifyEpoch))
            return
        }
        let keepsSpotify = identity.map { shown == .spotify(identity: $0, epoch: epoch, spotifyEpoch: spotifyEpoch) }
            ?? false
        let resizing = url.map { shown == .cover(url: $0, epoch: epoch) } ?? false
        var cover = url.flatMap { loader.cached($0, pixels: pixels) }
        if !keepsSpotify {
            if let url, let cover {
                publish(cover, shown: .cover(url: url, epoch: epoch))
            } else if !resizing {
                publish(nil, shown: nil)
            }
        }
        guard cover == nil || identity != nil else { return }
        var showsSpotify = keepsSpotify
        await ArtworkRace.run(fallback: cover == nil ? url : nil, identity: identity, loader: loader,
                              resolver: resolver, pixels: pixels) { loaded in
            guard current == request, epoch == loader.epoch, !Task.isCancelled, let url else { return }
            cover = loaded
            guard !showsSpotify, loaded != nil || !resizing else { return }
            publish(loaded, shown: loaded == nil ? nil : .cover(url: url, epoch: epoch))
        } preferredLoaded: { outcome in
            guard current == request, epoch == loader.epoch, !Task.isCancelled, let identity, let resolver,
                  spotifyEpoch == resolver.epoch, resolver.isAvailable
            else { return }
            switch outcome {
            case .shown(let match, let image):
                showsSpotify = true
                publish(image, match: match,
                        shown: .spotify(identity: identity, epoch: epoch, spotifyEpoch: spotifyEpoch))
            case .miss where showsSpotify:
                // The match went away (its time ran out and the server now has none): back to the cover.
                showsSpotify = false
                if let url, let cover {
                    publish(cover, shown: .cover(url: url, epoch: epoch))
                } else {
                    publish(nil, shown: nil)
                }
            case .miss, .unknown:
                break
            }
        }
    }

    private func publish(_ image: UIImage?, match: SpotifyArtworkMatch? = nil, shown: Shown?) {
        self.image = image
        self.match = image == nil ? nil : match
        self.shown = shown
    }
}

/// Loads a cover and its Spotify art side by side, reporting each on the main actor as it lands. Callers check
/// that the answer is still theirs before showing it.
enum ArtworkRace {
    enum Preferred: Sendable {
        /// A match whose image decoded.
        case shown(SpotifyArtworkMatch, UIImage)
        /// No confident match.
        case miss
        /// Unknown right now, or the image didn't load: keep what shows.
        case unknown
    }

    private enum Outcome: Sendable {
        case cover(UIImage?)
        case preferred(Preferred)
    }

    /// The loader's and resolver's epochs are taken now; no image load starts (and no answer counts) once either
    /// moved on, Spotify stopped counting or the task was cancelled.
    @MainActor
    static func run(fallback url: URL?, identity: ArtworkIdentity?, loader: ArtworkLoader,
                    resolver: SpotifyArtworkResolver?, pixels: Int,
                    fallbackLoaded: (UIImage?) -> Void, preferredLoaded: (Preferred) -> Void) async {
        let epoch = loader.epoch
        let spotifyEpoch = resolver?.epoch ?? 0
        await withTaskGroup(of: Outcome.self) { group in
            if let url {
                group.addTask { .cover(await cover(url, loader: loader, epoch: epoch, pixels: pixels)) }
            }
            if let identity, let resolver {
                group.addTask {
                    .preferred(await preferred(identity, loader: loader, epoch: epoch, resolver: resolver,
                                               spotifyEpoch: spotifyEpoch, pixels: pixels))
                }
            }
            for await outcome in group {
                switch outcome {
                case .cover(let image): fallbackLoaded(image)
                case .preferred(let preferred): preferredLoaded(preferred)
                }
            }
        }
    }

    @MainActor
    private static func cover(_ url: URL, loader: ArtworkLoader, epoch: Int, pixels: Int) async -> UIImage? {
        guard !Task.isCancelled, loader.epoch == epoch else { return nil }
        let image = await loader.image(for: url, pixels: pixels)
        return loader.epoch == epoch ? image : nil
    }

    @MainActor
    private static func preferred(_ identity: ArtworkIdentity, loader: ArtworkLoader, epoch: Int,
                                  resolver: SpotifyArtworkResolver, spotifyEpoch: Int, pixels: Int) async -> Preferred {
        // Checked on the main actor before each stage starts and after it ends.
        func current() -> Bool {
            !Task.isCancelled && loader.epoch == epoch && resolver.epoch == spotifyEpoch && resolver.isAvailable
        }
        guard current() else { return .unknown }
        switch await resolver.lookup(identity) {
        case .match(let match):
            guard current() else { return .unknown }
            guard let image = await loader.image(for: match.imageURL, pixels: pixels), current() else {
                return .unknown
            }
            return .shown(match, image)
        case .miss:
            return current() ? .miss : .unknown
        case .unknown:
            return .unknown
        }
    }
}

/// Art sizes asked of `/api/art` (the server clamps to 64-1000 px). The decoded size follows the view instead.
enum ArtworkSize {
    static let row = 160
    static let card = 320
    static let header = 600
}
