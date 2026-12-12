import Foundation

/// An artist by page id (`UC…`), and what the URL offered with it is.
struct ArtistReference: Hashable, Sendable {
    enum Art: Hashable, Sendable {
        /// The artist page's own photo: the one to keep.
        case page
        /// A photo from a card (search, Home, related artists): good until the page's is known.
        case card
        /// Not a photo of them (a song's cover), or nothing.
        case none
    }

    let id: String
    /// Other ids the server says are the same artist.
    var aliases: [String] = []
    let art: Art

    /// A card's artist; nil for other cards.
    static func card(_ card: BrowseCard) -> ArtistReference? {
        card.kind == .artist ? ArtistReference(id: card.id, art: .card) : nil
    }

    /// The artist of a page, under the id it was asked for by and the channel's own.
    static func page(_ page: ArtistPage) -> ArtistReference {
        ArtistReference(id: page.id, aliases: page.channelID.map { $0 == page.id ? [] : [$0] } ?? [], art: .page)
    }

    /// An artist known by id whose tile only has a song's cover; nil without an id.
    static func tile(_ id: String?) -> ArtistReference? {
        id.map { ArtistReference(id: $0, art: .none) }
    }
}

/// The one photo each artist has in this app, by page id: the first one their page showed (a card's until then), the
/// same on every surface and every visit, whatever URL the server offers later. Remembered per server across launches.
/// An artist with a photo here is never looked up by name.
///
/// Not observable: a choice learned while a picture shows counts from the next time one is shown.
@MainActor
final class ArtistPhotos {
    struct Photo: Codable, Sendable {
        let url: URL
        let isFromPage: Bool
    }

    static let maxArtists = 500
    static let maxAge: TimeInterval = 180 * 24 * 60 * 60

    private let index: ArtworkIndex<Photo>

    init(server: ServerAddress? = nil, disk: ArtworkDiskCache? = nil,
         now: @escaping @MainActor () -> Date = { Date() }) {
        index = ArtworkIndex(table: "artists", disk: disk, maxRows: Self.maxArtists, maxAge: Self.maxAge, now: now) {
            ArtworkSource.isFetchable($0.url) && $0.url.absoluteString.utf8.count <= 2048
        }
        index.select(server?.baseURL.absoluteString ?? "")
    }

    func serverDidChange(to server: ServerAddress) {
        index.select(server.baseURL.absoluteString)
    }

    func flush() async {
        await index.flush()
    }

    /// The photo to show for `artist`, given the URL that came with it; nil when no photo of them is known.
    func photo(of artist: ArtistReference, offered: URL?) -> URL? {
        let kept = kept(artist)
        switch artist.art {
        case .page: return kept.flatMap { $0.isFromPage ? $0.url : nil } ?? offered ?? kept?.url
        case .card: return kept?.url ?? offered
        case .none: return kept?.url
        }
    }

    /// `url`, offered for `artist`, loaded. It becomes their photo if they have none, if it is their page's and the kept
    /// one isn't, or if the kept one is gone (`replacing`).
    func loaded(_ url: URL, for artist: ArtistReference, replacing: Bool) {
        guard artist.art != .none else { return }
        let kept = kept(artist)
        let isFromPage = artist.art == .page
        let photo: Photo
        if let kept, !replacing, kept.isFromPage || !isFromPage {
            photo = kept
        } else {
            photo = Photo(url: url, isFromPage: isFromPage)
        }
        for id in [artist.id] + artist.aliases where index.row([id])?.value.url != photo.url
            || index.row([id])?.value.isFromPage != photo.isFromPage {
            index.set(photo, for: [id])
        }
    }

    /// The best of what is kept under the artist's ids: a page's photo before a card's.
    private func kept(_ artist: ArtistReference) -> Photo? {
        let photos = ([artist.id] + artist.aliases).compactMap { index.row([$0])?.value }
        return photos.first(where: \.isFromPage) ?? photos.first
    }
}
