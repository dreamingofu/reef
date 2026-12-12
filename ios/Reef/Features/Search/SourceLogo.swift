import SwiftUI

/// A source's logo, packaged with the app (`Resources/SourceLogos.xcassets`, provenance in `ios/SOURCE_LOGOS.md`);
/// never fetched. A key the app doesn't know gets a plain music symbol, not a made-up mark.
struct SourceLogo: View {
    let key: String
    var size: CGFloat = 28

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        Group {
            if TrackID.sourceKeys.contains(key) {
                Image("source-logo-\(key)")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ReefTheme.fill)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        // Black and white tiles keep an edge on a canvas of the same colour.
        .overlay(shape.strokeBorder(ReefTheme.outline, lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}
