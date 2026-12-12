import SwiftUI

/// What goes with Spotify art, beside it and never on it: the mark, and a way to the match in Spotify. No words say
/// where the art came from (the owner's choice), on screen or to VoiceOver. Each piece shows only while Spotify's image
/// is the one showing.

/// The Spotify mark (the packaged `source-logo-sp` tile, as the Search source strip shows it) at the size of the
/// text beside it. Decorative. Nothing at all where `showsSpotifyGlyph` is off.
struct SpotifyGlyph: View {
    @Environment(\.showsSpotifyGlyph) private var isShown
    @ScaledMetric(relativeTo: .caption) private var side: CGFloat = 14

    var body: some View {
        if isShown {
            SourceLogo(key: "sp", size: side)
        }
    }
}

extension EnvironmentValues {
    /// Whether `SpotifyGlyph` draws. Home's own content turns it off; the art itself and its way to Spotify stay, and
    /// everywhere else the mark shows as before.
    @Entry var showsSpotifyGlyph = true
}

/// A context menu's item for Spotify art, set apart without a heading: the matched entity in Spotify.
struct SpotifyArtworkMenuSection: View {
    let match: SpotifyArtworkMatch?

    var body: some View {
        if let match {
            Section {
                Link(destination: match.spotifyURL) {
                    Label("Open in Spotify", systemImage: "arrow.up.right.square")
                }
                .accessibilityIdentifier("artwork.spotifyMenuLink")
            }
        }
    }
}

extension View {
    /// For a row or card showing Spotify art: a VoiceOver action opening the matched entity, as its menu does.
    /// Nothing changes the view's structure, so the art inside keeps its state.
    func spotifyArtworkAccessibility(_ match: SpotifyArtworkMatch?) -> some View {
        modifier(SpotifyArtworkAccessibility(match: match))
    }
}

private struct SpotifyArtworkAccessibility: ViewModifier {
    let match: SpotifyArtworkMatch?
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .accessibilityActions {
                if let match {
                    Button("Open in Spotify") {
                        openURL(match.spotifyURL)
                    }
                }
            }
    }
}
