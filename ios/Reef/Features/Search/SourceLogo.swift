import SwiftUI
import UIKit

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

extension SourceLogo {
    /// The logo at a menu row's size: menus draw images as they are, at their own size, so it is scaled and rounded
    /// here. nil for a key the app doesn't know (the row is then its name alone).
    @MainActor
    static func menuImage(_ key: String) -> Image? {
        if let known = menuImages[key] { return known }
        guard TrackID.sourceKeys.contains(key), let logo = UIImage(named: "source-logo-\(key)") else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: 26, height: 26)
        let drawn = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            UIBezierPath(roundedRect: bounds, cornerRadius: bounds.width * 0.225).addClip()
            logo.draw(in: bounds)
        }
        let image = Image(uiImage: drawn.withRenderingMode(.alwaysOriginal))
        menuImages[key] = image
        return image
    }

    @MainActor private static var menuImages: [String: Image] = [:]
}
