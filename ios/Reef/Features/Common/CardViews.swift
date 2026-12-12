import SwiftUI

/// The width of a card in a sideways shelf: wider at accessibility text sizes, so titles still fit.
struct CardWidth {
    static func value(for size: DynamicTypeSize) -> CGFloat {
        size.isAccessibilitySize ? 240 : 150
    }
}

/// Art over a title and a subtitle, for sideways shelves. With an `identity` the art may be Spotify's; the
/// subtitle line then carries the Spotify mark, and `provenance` (when given) tells the parent, which owns the
/// card's context menu.
struct CardTile: View {
    let artwork: URL?
    var identity: ArtworkIdentity?
    var artist: ArtistReference?
    let title: String
    var subtitle: String?
    var isCircle = false
    /// Takes its column's width (grids) instead of a shelf card's fixed width.
    var fillsWidth = false
    var provenance: Binding<SpotifyArtworkMatch?>?
    /// The cards after this one, loaded ahead.
    var upcoming: (@MainActor () -> [ArtworkPreload])?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var ownMatch: SpotifyArtworkMatch?

    init(artwork: URL?, identity: ArtworkIdentity? = nil, artist: ArtistReference? = nil, title: String,
         subtitle: String? = nil, isCircle: Bool = false, fillsWidth: Bool = false,
         provenance: Binding<SpotifyArtworkMatch?>? = nil, upcoming: (@MainActor () -> [ArtworkPreload])? = nil) {
        self.artwork = artwork
        self.identity = identity
        self.artist = artist
        self.title = title
        self.subtitle = subtitle
        self.isCircle = isCircle
        self.fillsWidth = fillsWidth
        self.provenance = provenance
        self.upcoming = upcoming
    }

    private var match: Binding<SpotifyArtworkMatch?> { provenance ?? $ownMatch }

    var body: some View {
        // An artist's name is centred under the round portrait; everything else starts at the cover's edge.
        VStack(alignment: isCircle ? .center : .leading, spacing: 2) {
            // On a shelf the cover is always its card's full square: long titles make the shelf taller, never a cover
            // smaller.
            let side = fillsWidth ? nil : CardWidth.value(for: typeSize)
            ArtworkView(url: artwork, identity: identity, artist: artist, cornerRadius: ReefTheme.Radius.cover,
                        isCircle: isCircle, provenance: match, upcoming: upcoming)
                .frame(width: side, height: side)
                .padding(.bottom, 6)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(isCircle ? .center : .leading)
            if match.wrappedValue != nil || (subtitle?.isEmpty == false) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if match.wrappedValue != nil {
                        SpotifyGlyph()
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(ReefTheme.muted)
                            .lineLimit(2)
                            .multilineTextAlignment(isCircle ? .center : .leading)
                    }
                }
            }
        }
        .frame(width: fillsWidth ? nil : CardWidth.value(for: typeSize), alignment: isCircle ? .top : .topLeading)
        .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: isCircle ? .top : .topLeading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .spotifyArtworkAccessibility(match.wrappedValue)
    }
}

/// A sideways shelf of cards under a heading.
struct ShelfSection<Content: View, Accessory: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let accessory: () -> Accessory
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            ShelfHeading(title: title, subtitle: subtitle, accessory: accessory)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    content()
                }
                .padding(.horizontal)
            }
            .scrollIndicators(.hidden)
        }
    }
}

/// A shelf's bold name with what it is in small words over it, and its actions at the end of the row.
struct ShelfHeading<Accessory: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom) {
                heading
                Spacer()
                accessory()
            }
            VStack(alignment: .leading, spacing: 4) {
                heading
                accessory()
            }
        }
        .padding(.horizontal)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(ReefTheme.muted)
            }
            Text(title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
        }
    }
}

extension ShelfSection where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }
}

/// An album, playlist or artist card that opens its page, or a song card that plays `queue` from it.
struct BrowseCardLink: View {
    @Environment(PlaybackController.self) private var playback
    @Environment(ServerSettings.self) private var settings
    let card: BrowseCard
    /// The songs among the shelf's cards (a song card plays them from itself).
    var queue: [Track] = []
    /// The artist an album card is by when the card itself doesn't say (an artist page's releases).
    var artist: String?
    /// The shelf's cards: the ones after this one are loaded ahead.
    var shelf: [BrowseCard] = []
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        if let route = card.route {
            NavigationLink(value: route) {
                tile
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("card.\(card.id)")
            .contextMenu {
                SpotifyArtworkMenuSection(match: artworkMatch)
            }
        } else if let track = card.track {
            Button {
                let tracks = queue.isEmpty ? [track] : queue
                playback.play(tracks, startingAt: tracks.firstIndex(of: track) ?? 0)
            } label: {
                tile
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("card.\(card.id)")
            .accessibilityHint("Plays this song")
            .contextMenu {
                TrackActions(track: track)
                SpotifyArtworkMenuSection(match: artworkMatch)
            }
        }
    }

    private var tile: some View {
        CardTile(artwork: artwork(card), identity: .card(card, artist: artist), artist: .card(card), title: card.title,
                 subtitle: subtitle, isCircle: card.kind == .artist, provenance: $artworkMatch) {
            guard let index = shelf.firstIndex(of: card) else { return [] }
            return shelf.following(index, limit: ArtworkPreload.cardCount).map { card in
                ArtworkPreload(url: artwork(card), identity: .card(card, artist: artist), artist: .card(card))
            }
        }
    }

    private func artwork(_ card: BrowseCard) -> URL? {
        if let track = card.track {
            return settings.api.artworkURL(for: track.id, size: ArtworkSize.card)
        }
        return card.thumb
    }

    private var subtitle: String? {
        let kind = switch card.kind {
        case .album: "Album"
        case .playlist: "Playlist"
        case .artist: "Artist"
        case .track: "Song"
        }
        // The server's own line may already start with the kind.
        if let subtitle = card.subtitle, subtitle.hasPrefix(kind) { return subtitle }
        return [kind, card.subtitle].compactMap { $0 }.joined(separator: " · ")
    }
}

/// An album, playlist or artist as a list row (search results, mood pages).
struct BrowseCardRow: View {
    @Environment(\.openRoute) private var openRoute
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var artSide: CGFloat = 48
    let card: BrowseCard
    /// Runs on a tap, just before the page opens (Search dismisses its keyboard). Without it the row is a plain
    /// navigation link.
    var onSelect: (() -> Void)?
    /// At accessibility text sizes, caps the art and bounds the subtitle to three lines, so the text keeps the row's
    /// width (Search).
    var adaptsToAccessibilityText = false
    @State private var artworkMatch: SpotifyArtworkMatch?

    var body: some View {
        if let route = card.route {
            Group {
                if let onSelect {
                    Button {
                        onSelect()
                        openRoute(route)
                    } label: {
                        HStack(spacing: 8) {
                            label
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    NavigationLink(value: route) {
                        label
                    }
                }
            }
            .accessibilityIdentifier("card.\(card.id)")
            .spotifyArtworkAccessibility(artworkMatch)
            .contextMenu {
                SpotifyArtworkMenuSection(match: artworkMatch)
            }
        }
    }

    private var adapts: Bool {
        adaptsToAccessibilityText && typeSize.isAccessibilitySize
    }

    private var label: some View {
        HStack(spacing: 12) {
            let side = adapts ? min(artSide, 56) : artSide
            ArtworkView(url: card.thumb, identity: .card(card), artist: .card(card), isCircle: card.kind == .artist,
                        provenance: $artworkMatch) {
                // The same art, at the size of the page the row opens.
                [ArtworkPreload(url: card.thumb, identity: .card(card), artist: .card(card),
                                pixels: ArtworkPixels.bucket(side: PageArt.maxSide, scale: displayScale))]
            }
                .frame(width: side, height: side)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.title)
                    .font(.callout)
                    .lineLimit(adapts ? nil : 2)
                if artworkMatch != nil || card.subtitle != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if artworkMatch != nil {
                            SpotifyGlyph()
                        }
                        if let subtitle = card.subtitle {
                            Text(subtitle)
                                .font(.footnote)
                                .foregroundStyle(ReefTheme.muted)
                                .lineLimit(adapts ? 3 : 1)
                        }
                    }
                }
            }
        }
    }
}
