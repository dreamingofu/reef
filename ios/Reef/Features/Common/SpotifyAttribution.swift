import SwiftUI

/// Where Spotify art came from, said next to it and never on it: the art is Spotify's, the audio is whatever the
/// track plays (these views never mention audio). Each piece shows only while Spotify's image is the one showing.

/// The Spotify mark (the packaged `source-logo-sp` tile, as the Search source strip shows it) at the size of the
/// text beside it. Decorative: the row or link it sits in says it in words. Nothing at all where
/// `showsSpotifyGlyph` is off.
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
    /// Whether `SpotifyGlyph` draws. Home's own content turns it off; the art itself, its VoiceOver value and its
    /// context menu's Spotify section stay, and everywhere else the mark shows as before.
    @Entry var showsSpotifyGlyph = true
}

/// Under a page's or the player's art: "Artwork from Spotify", opening the matched song, album or artist there.
struct SpotifyArtworkLink: View {
    let match: SpotifyArtworkMatch

    var body: some View {
        Link(destination: match.spotifyURL) {
            HStack(spacing: 6) {
                SpotifyGlyph()
                Text("Artwork from Spotify")
                Image(systemName: "arrow.up.right")
                    .imageScale(.small)
                    .accessibilityHidden(true)
            }
            .font(.footnote)
            // White stepped back, readable on charcoal and on a page in its cover's colour alike.
            .foregroundStyle(.white.opacity(0.75))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Artwork from Spotify")
        .accessibilityHint("Opens \(match.title) in Spotify")
        .accessibilityIdentifier("artwork.spotifyLink")
    }
}

/// A context menu's section for Spotify art: the matched entity in Spotify.
struct SpotifyArtworkMenuSection: View {
    let match: SpotifyArtworkMatch?

    var body: some View {
        if let match {
            Section("Artwork from Spotify") {
                Link(destination: match.spotifyURL) {
                    Label("Open in Spotify", systemImage: "arrow.up.right.square")
                }
                .accessibilityIdentifier("artwork.spotifyMenuLink")
            }
        }
    }
}

extension View {
    /// For a row or card showing Spotify art: VoiceOver hears "Artwork from Spotify" and gets an action opening the
    /// matched entity. Nothing changes the view's structure, so the art inside keeps its state.
    func spotifyArtworkAccessibility(_ match: SpotifyArtworkMatch?) -> some View {
        modifier(SpotifyArtworkAccessibility(match: match))
    }
}

private struct SpotifyArtworkAccessibility: ViewModifier {
    let match: SpotifyArtworkMatch?
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .accessibilityValue(match == nil ? Text("") : Text("Artwork from Spotify"))
            .accessibilityActions {
                if let match {
                    Button("Open artwork in Spotify") {
                        openURL(match.spotifyURL)
                    }
                }
            }
    }
}
