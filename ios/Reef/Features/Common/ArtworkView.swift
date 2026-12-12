import SwiftUI

/// Cover art from the server (or a remote thumbnail), over a placeholder that stays when there is none.
/// Decorative: the row or card it sits in says what it is.
///
/// With an `identity` (a song, album or artist named by its metadata) it may show Spotify's art of exactly that instead
/// of the server's cover: from the start, never by replacing a cover already on screen. `provenance` receives the
/// Spotify match while (and only while) its image is the one showing, so the surrounding view can say where the art is
/// from. With an `artist` known by page id, the photo kept for them (`ArtistPhotos`) comes before any lookup by name.
///
/// `upcoming` is what will probably show next; it is loaded ahead, at this view's size, while this view shows.
struct ArtworkView: View {
    let url: URL?
    var identity: ArtworkIdentity?
    var artist: ArtistReference?
    var cornerRadius: CGFloat = ReefTheme.Radius.thumb
    var isCircle = false
    var provenance: Binding<SpotifyArtworkMatch?>?
    /// Receives the colour of the picture showing (`ArtworkTint`).
    var tint: Binding<ArtworkTint?>?
    var upcoming: (@MainActor () -> [ArtworkPreload])?
    @Environment(\.artworkLoader) private var loader
    @Environment(\.artworkResolver) private var resolver
    @Environment(\.artistPhotos) private var photos
    @Environment(\.displayScale) private var displayScale
    @State private var slot = ArtworkSlot()
    /// The decode size this view needs (its side in pixels, stepped); 0 until it has been laid out.
    @State private var pixels = 0

    init(url: URL?, identity: ArtworkIdentity? = nil, artist: ArtistReference? = nil,
         cornerRadius: CGFloat = ReefTheme.Radius.thumb, isCircle: Bool = false,
         provenance: Binding<SpotifyArtworkMatch?>? = nil, tint: Binding<ArtworkTint?>? = nil,
         upcoming: (@MainActor () -> [ArtworkPreload])? = nil) {
        self.url = url
        self.identity = identity
        self.artist = artist
        self.cornerRadius = cornerRadius
        self.isCircle = isCircle
        self.provenance = provenance
        self.tint = tint
        self.upcoming = upcoming
    }

    var body: some View {
        let request = ArtworkRequest(subject: ArtworkSubject(url: url, identity: identity, artist: artist),
                                     pixels: pixels, epoch: loader?.epoch ?? 0,
                                     spotifyEpoch: identity == nil ? 0 : resolver?.epoch ?? 0)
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
            .artworkTint(of: slot.image, into: tint)
            .task(id: request) {
                guard pixels > 0 else { return }
                await slot.show(url, identity: identity, artist: artist, using: loader, resolver: resolver,
                                photos: photos, pixels: pixels)
            }
            .task(id: request) {
                guard pixels > 0, let upcoming, let loader else { return }
                // A row flung past never looks ahead.
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                await ArtworkPreload.run(upcoming(), pixels: pixels, loader: loader, resolver: resolver, photos: photos)
            }
            .onDisappear {
                slot.wentOffScreen(using: loader, resolver: resolver, pixels: pixels)
            }
            .onChange(of: slot.match, initial: true) { _, match in
                if let provenance, provenance.wrappedValue != match {
                    provenance.wrappedValue = match
                }
            }
    }
}

/// What an artwork view is given to show.
struct ArtworkSubject: Equatable {
    let url: URL?
    let identity: ArtworkIdentity?
    let artist: ArtistReference?
}

/// What an artwork view loads: a new subject, size step, server epoch or Spotify epoch starts over.
private struct ArtworkRequest: Equatable {
    let subject: ArtworkSubject
    let pixels: Int
    let epoch: Int
    let spotifyEpoch: Int
}

/// The image one artwork view shows. Only the latest `show` publishes: SwiftUI cancels the task of a replaced URL,
/// but the shared load it awaits keeps running (other views may want it), so an old answer must not land here; nor
/// may one that arrives after the server changed (the loader's epoch moved on), even for the same URL.
///
/// What shows is settled once per subject. Art in memory shows at once (a smaller copy of it until the right size is
/// there). Otherwise the server's cover and Spotify's art load side by side and one of them shows (`ArtworkRace`).
/// From then on a picture only gets sharper: Spotify art that arrives after the cover showed waits in the caches for
/// the next view, or for this one to leave the screen (`wentOffScreen`). Only Spotify art that stops counting (switched off, no match any more) gives way to the cover.
@MainActor
@Observable
final class ArtworkSlot {
    private(set) var image: UIImage?
    /// The Spotify match `image` is, only while it is.
    private(set) var match: SpotifyArtworkMatch?
    @ObservationIgnored private let grace: Duration
    @ObservationIgnored private var request = 0
    /// What `image` is, and for what it was chosen.
    @ObservationIgnored private var shown: Shown?

    private struct Shown {
        enum Art: Equatable {
            case cover(URL)
            case spotify(epoch: Int)
        }

        let art: Art
        let subject: ArtworkSubject
        let epoch: Int
    }

    init(grace: Duration = ArtworkRace.grace) {
        self.grace = grace
    }

    func show(_ url: URL?, identity: ArtworkIdentity? = nil, artist: ArtistReference? = nil,
              using loader: ArtworkLoader?, resolver: SpotifyArtworkResolver? = nil, photos: ArtistPhotos? = nil,
              pixels: Int = ArtworkPixels.standard) async {
        // A task already cancelled (its view moved on) neither counts as the latest request nor publishes.
        guard !Task.isCancelled else { return }
        request += 1
        let current = request
        let subject = ArtworkSubject(url: url, identity: identity, artist: artist)
        let resolver = identity == nil ? nil : resolver.flatMap { $0.available() ? $0 : nil }
        guard let loader else {
            publish(nil, shown: nil)
            return
        }
        let epoch = loader.epoch
        let spotifyEpoch = resolver?.epoch ?? 0
        let shown = shown?.epoch == epoch ? shown : nil
        // The same name isn't enough: another artist of that name has their own photo.
        let keepsSpotify = resolver != nil && shown?.subject.identity == identity && shown?.subject.artist == artist
            && shown?.art == .spotify(epoch: spotifyEpoch)
        // An artist's own photo, by id, comes before anything found by their name.
        let photo = keepsSpotify ? nil : artist.flatMap { photos?.photo(of: $0, offered: url) }
        let lookup = photo == nil ? identity : nil
        var cover = ArtworkCover(url: photo ?? url, offered: url, artist: artist, photos: photos)
        var keepsCover = false
        if case .cover(let showing) = shown?.art, shown?.subject == subject || showing == cover.url {
            // The cover on screen stays the one, whatever was learned since.
            cover.url = showing
            keepsCover = true
        }

        func isCurrent() -> Bool {
            current == request && epoch == loader.epoch && !Task.isCancelled
        }
        func showCover(_ image: UIImage, of url: URL) {
            publish(image, shown: Shown(art: .cover(url), subject: subject, epoch: epoch))
        }
        func showSpotify(_ image: UIImage, _ match: SpotifyArtworkMatch) {
            publish(image, match: match,
                    shown: Shown(art: .spotify(epoch: spotifyEpoch), subject: subject, epoch: epoch))
        }

        var showsSpotify = keepsSpotify
        if !keepsCover, let lookup, let resolver, let match = resolver.cached(lookup) {
            if let image = loader.cached(match.imageURL, pixels: pixels) {
                showSpotify(image, match)
                return
            }
            if !showsSpotify, let image = loader.preview(match.imageURL, pixels: pixels) {
                showSpotify(image, match)
                showsSpotify = true
            }
        }
        if showsSpotify, let lookup, let resolver {
            let outcome = await ArtworkRace.preferred(lookup, loader: loader, resolver: resolver, pixels: pixels)
            guard isCurrent(), spotifyEpoch == resolver.epoch, resolver.isAvailable else { return }
            switch outcome {
            case .shown(let match, let image):
                showSpotify(image, match)
            case .miss:
                // The match went away (its time ran out and the server now has none): back to the cover.
                let loaded = await cover.load(with: loader, pixels: pixels)
                guard isCurrent() else { return }
                if let loaded {
                    showCover(loaded.image, of: loaded.url)
                } else {
                    publish(nil, shown: nil)
                }
            case .unknown:
                break
            }
            return
        }

        if let url = cover.url {
            if let image = loader.cached(url, pixels: pixels) {
                showCover(image, of: url)
                cover.remember(url)
                await warm(lookup, loader: loader, resolver: resolver, pixels: pixels)
                return
            }
            if !keepsCover, let image = loader.preview(url, pixels: pixels) {
                showCover(image, of: url)
                keepsCover = true
            }
        }
        if keepsCover {
            if let loaded = await cover.load(with: loader, pixels: pixels), isCurrent() {
                showCover(loaded.image, of: loaded.url)
            }
            await warm(lookup, loader: loader, resolver: resolver, pixels: pixels)
            return
        }

        publish(nil, shown: nil)
        await ArtworkRace.run(cover: cover, identity: lookup, loader: loader, resolver: resolver, pixels: pixels,
                              grace: grace) { winner in
            guard isCurrent() else { return }
            switch winner {
            case .cover(let image, let url):
                showCover(image, of: url)
            case .spotify(let match, let image):
                showSpotify(image, match)
            }
        }
    }

    /// The view left the screen but keeps its state (a lazy list, another tab): a cover showing for a song or album takes
    /// Spotify's art if that is ready in memory, where nobody sees it change. An artist keeps the picture they have.
    func wentOffScreen(using loader: ArtworkLoader?, resolver: SpotifyArtworkResolver?, pixels: Int) {
        guard let loader, let resolver, let shown, shown.epoch == loader.epoch, case .cover = shown.art,
              shown.subject.artist == nil, let identity = shown.subject.identity,
              let match = resolver.cached(identity), let image = loader.cached(match.imageURL, pixels: pixels)
        else { return }
        // Nothing still on its way for the cover may land over it.
        request += 1
        publish(image, match: match,
                shown: Shown(art: .spotify(epoch: resolver.epoch), subject: shown.subject, epoch: shown.epoch))
    }

    /// Gets Spotify's art of what shows as a cover ready for the next view of it.
    private func warm(_ identity: ArtworkIdentity?, loader: ArtworkLoader, resolver: SpotifyArtworkResolver?,
                      pixels: Int) async {
        guard let identity, let resolver else { return }
        _ = await ArtworkRace.preferred(identity, loader: loader, resolver: resolver, pixels: pixels) { .speculative }
    }

    private func publish(_ image: UIImage?, match: SpotifyArtworkMatch? = nil, shown: Shown?) {
        self.image = image
        self.match = image == nil ? nil : match
        self.shown = shown
    }
}

/// The server's side of a picture: a cover, or an artist's kept photo with the URL that was offered as its stand-in.
@MainActor
struct ArtworkCover {
    var url: URL?
    var offered: URL?
    var artist: ArtistReference?
    var photos: ArtistPhotos?

    /// Loads the cover, or the offered one when a kept photo doesn't load; the offered one is kept instead only if the
    /// kept one is gone for good.
    func load(with loader: ArtworkLoader, pixels: Int) async -> (image: UIImage, url: URL)? {
        let epoch = loader.epoch
        guard let url, !Task.isCancelled else { return nil }
        if let image = await loader.image(for: url, pixels: pixels) {
            guard loader.epoch == epoch else { return nil }
            remember(url)
            return (image, url)
        }
        guard let offered, offered != url, !Task.isCancelled, loader.epoch == epoch,
              let image = await loader.image(for: offered, pixels: pixels), loader.epoch == epoch
        else { return nil }
        remember(offered, replacing: loader.isGone(url, pixels: pixels))
        return (image, offered)
    }

    /// `url` loaded: an artist's photo is kept as theirs.
    func remember(_ url: URL, replacing: Bool = false) {
        guard let artist, let photos else { return }
        photos.loaded(url, for: artist, replacing: replacing)
    }
}

/// Loads a cover and its Spotify art side by side and reports the one to show, once, on the main actor. Callers check
/// that the answer is still theirs before showing it.
///
/// The first one ready shows. Only when the match is known already, so its image may be a moment away on disk, does a
/// cover wait for it, and no longer than `grace` after the start. When the cover wins, Spotify's art still fills the
/// caches, so the next view has it from the start; when Spotify's art wins, a cover still queued is dropped.
enum ArtworkRace {
    /// How long after a view asked a cover may be held back for a known match's image: too short to notice.
    static let grace = Duration.milliseconds(75)

    enum Winner {
        case cover(UIImage, URL)
        case spotify(SpotifyArtworkMatch, UIImage)
    }

    enum Preferred: Sendable {
        /// A match whose image decoded.
        case shown(SpotifyArtworkMatch, UIImage)
        /// No confident match.
        case miss
        /// Unknown right now, or the image didn't load: keep what shows.
        case unknown
    }

    private enum Event: Sendable {
        case cover(UIImage, URL)
        case noCover
        case preferred(Preferred)
        case graceOver
    }

    @MainActor
    private final class Progress {
        var isDecided = false
    }

    @MainActor
    static func run(cover: ArtworkCover, identity: ArtworkIdentity?, loader: ArtworkLoader,
                    resolver: SpotifyArtworkResolver?, pixels: Int, grace: Duration = ArtworkRace.grace,
                    show: (Winner) -> Void) async {
        let progress = Progress()
        let isKnown = identity.flatMap { resolver?.cached($0) } != nil
        await withTaskGroup(of: Event.self) { group in
            var waitsForCover = cover.url != nil
            var waitsForSpotify = false
            var held: (UIImage, URL)?
            var graceIsOver = false
            if waitsForCover {
                group.addTask {
                    guard let loaded = await cover.load(with: loader, pixels: pixels) else { return .noCover }
                    return .cover(loaded.image, loaded.url)
                }
            }
            if let identity, let resolver {
                waitsForSpotify = true
                group.addTask {
                    // Once the cover shows, the rest is for the next view.
                    .preferred(await preferred(identity, loader: loader, resolver: resolver, pixels: pixels) {
                        progress.isDecided ? .speculative : .visible
                    })
                }
                if isKnown {
                    group.addTask {
                        try? await Task.sleep(for: grace)
                        return .graceOver
                    }
                }
            }
            @MainActor func decide(_ winner: Winner) {
                guard !progress.isDecided else { return }
                progress.isDecided = true
                show(winner)
            }
            for await event in group {
                switch event {
                case .cover(let image, let url):
                    waitsForCover = false
                    if isKnown, waitsForSpotify, !graceIsOver {
                        held = (image, url)
                    } else {
                        decide(.cover(image, url))
                    }
                case .noCover:
                    waitsForCover = false
                case .preferred(.shown(let match, let image)):
                    waitsForSpotify = false
                    decide(.spotify(match, image))
                    group.cancelAll()
                case .preferred:
                    waitsForSpotify = false
                    if let held { decide(.cover(held.0, held.1)) }
                case .graceOver:
                    graceIsOver = true
                    if let held { decide(.cover(held.0, held.1)) }
                }
                if !waitsForCover, !waitsForSpotify {
                    group.cancelAll()
                }
            }
        }
    }

    /// Spotify's art of `identity`: the match, then its image. The loader's and resolver's epochs are taken now; no image
    /// load starts (and no answer counts) once either moved on, Spotify stopped counting or the task was cancelled.
    @MainActor
    static func preferred(_ identity: ArtworkIdentity, loader: ArtworkLoader, resolver: SpotifyArtworkResolver,
                          pixels: Int, priority: @MainActor () -> ArtworkPriority = { .visible }) async -> Preferred {
        let epoch = loader.epoch
        let spotifyEpoch = resolver.epoch
        // Checked on the main actor before each stage starts and after it ends.
        func current() -> Bool {
            !Task.isCancelled && loader.epoch == epoch && resolver.epoch == spotifyEpoch && resolver.isAvailable
        }
        guard current() else { return .unknown }
        switch await resolver.lookup(identity, priority: priority()) {
        case .match(let match):
            guard current() else { return .unknown }
            guard let image = await loader.image(for: match.imageURL, pixels: pixels, priority: priority()), current()
            else { return .unknown }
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
