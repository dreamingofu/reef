import SwiftUI

/// Search before anything is typed: the moods and genres of Home's feed as coloured tiles, two to a row, each with its
/// own picture tilted out of the corner. Each opens its playlists (or a search for its name).
struct BrowseTiles: View {
    let tiles: [MoodTile]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: ReefTheme.Gap.lg),
                            count: typeSize.isAccessibilitySize ? 1 : 2)
        VStack(alignment: .leading, spacing: ReefTheme.Gap.md) {
            SectionTitle("Browse all")
            LazyVGrid(columns: columns, spacing: ReefTheme.Gap.lg) {
                ForEach(tiles.indices, id: \.self) { index in
                    NavigationLink(value: tiles[index].route) {
                        BrowseTile(tile: tiles[index], color: Self.colors[index % Self.colors.count])
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("search.browse.\(index)")
                }
            }
        }
    }

    /// Deep enough for white words on every one of them (4.5:1 or more), and no two neighbours alike.
    private static let colors: [Color] = [
        Color(red: 0.76, green: 0.09, blue: 0.36), Color(red: 0, green: 0.40, blue: 0.36),
        Color(red: 0.16, green: 0.22, blue: 0.55), Color(red: 0.44, green: 0.13, blue: 0.75),
        Color(red: 0.62, green: 0.28, blue: 0.05), Color(red: 0.15, green: 0.40, blue: 0.20),
        Color(red: 0.48, green: 0.22, blue: 0.45), Color(red: 0.10, green: 0.38, blue: 0.56),
        Color(red: 0.66, green: 0.15, blue: 0.14), Color(red: 0.33, green: 0.33, blue: 0.42),
    ]
}

private struct BrowseTile: View {
    let tile: MoodTile
    let color: Color

    var body: some View {
        Text(tile.label)
            .font(.callout.bold())
            .foregroundStyle(.white)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .padding(10)
            .padding(.trailing, 44)
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
            .background(alignment: .bottomTrailing) {
                if tile.art != nil {
                    ArtworkView(url: tile.art, cornerRadius: ReefTheme.Radius.cover)
                        .frame(width: 62, height: 62)
                        .rotationEffect(.degrees(25))
                        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                        .offset(x: 14, y: 4)
                }
            }
            .background(color)
            .clipShape(RoundedRectangle(cornerRadius: ReefTheme.Radius.cover, style: .continuous))
            .contentShape(Rectangle())
    }
}
