import SwiftUI
import UIKit

/// The colour of a cover on screen, for the mini player, the player and page headers: read from the image already
/// showing (nothing is fetched for it) and darkened until white words on it stay readable.
struct ArtworkTint: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    /// Dark enough that white words keep 9:1, quiet white ones 5:1, and Reef's red still stands out.
    static let maxLuminance = 0.06
    /// The same for a card, or the lyrics, a step lighter than the page: white words keep 5:1.
    static let maxLiftedLuminance = 0.14
    /// Darker than this a cover says nothing: a plain grey, so the player still stands off the page.
    static let minLuminance = 0.012

    var color: Color { Color(red: red, green: green, blue: blue) }
    /// A step darker, for the foot of a gradient.
    var shade: Color { Color(red: red * 0.55, green: green * 0.55, blue: blue * 0.55) }
    /// Lighter, for a card on the tint and the lyrics.
    var lifted: Color {
        let (r, g, b) = liftedComponents
        return Color(red: r, green: g, blue: b)
    }

    var liftedComponents: (red: Double, green: Double, blue: Double) {
        var lifted = (red: red, green: green, blue: blue)
        for step in stride(from: 1.05, through: 1.6, by: 0.05) {
            let next = (red: min(red * step, 1), green: min(green * step, 1), blue: min(blue * step, 1))
            guard Self.luminance(next.red, next.green, next.blue) <= Self.maxLiftedLuminance else { break }
            lifted = next
        }
        return lifted
    }

    var luminance: Double { Self.luminance(red, green, blue) }

    /// A colour as a tint: the same hue, no brighter than white words allow and no darker than can be seen.
    init(red: Double, green: Double, blue: Double) {
        var (red, green, blue) = (min(max(red, 0), 1), min(max(green, 0), 1), min(max(blue, 0), 1))
        while Self.luminance(red, green, blue) > Self.maxLuminance {
            (red, green, blue) = (red * 0.95, green * 0.95, blue * 0.95)
        }
        if Self.luminance(red, green, blue) < Self.minLuminance {
            (red, green, blue) = (0.165, 0.165, 0.18)
        }
        (self.red, self.green, self.blue) = (red, green, blue)
    }

    /// WCAG relative luminance.
    static func luminance(_ red: Double, _ green: Double, _ blue: Double) -> Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// The image's leading colour: its pixels (a small copy of it) are grouped by hue, vivid ones counting most, and the
    /// heaviest group's average is taken. nil when it can't be drawn.
    static func leading(in image: UIImage) -> ArtworkTint? {
        guard let source = image.cgImage else { return nil }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // A see-through cover shows over the placeholder's grey.
            context.setFillColor(CGColor(red: 0.165, green: 0.165, blue: 0.18, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? leading(in: pixels) : nil
    }

    /// The same for raw RGBA pixels.
    static func leading(in pixels: [UInt8]) -> ArtworkTint? {
        struct Group {
            var weight = 0.0, red = 0.0, green = 0.0, blue = 0.0
        }
        // Twelve hues, then the greys.
        var groups = [Group](repeating: Group(), count: 13)
        for index in stride(from: 0, to: pixels.count - 3, by: 4) {
            let red = Double(pixels[index]) / 255
            let green = Double(pixels[index + 1]) / 255
            let blue = Double(pixels[index + 2]) / 255
            let high = max(red, green, blue), spread = high - min(red, green, blue)
            let saturation = high > 0 ? spread / high : 0
            var slot = 12
            if saturation > 0.18, high > 0.12 {
                let hue = switch high {
                case red: ((green - blue) / spread + 6).truncatingRemainder(dividingBy: 6)
                case green: (blue - red) / spread + 2
                default: (red - green) / spread + 4
                }
                slot = min(Int(hue * 2), 11)
            }
            let weight = slot == 12 ? 0.25 : 0.25 + saturation * high
            groups[slot].weight += weight
            groups[slot].red += red * weight
            groups[slot].green += green * weight
            groups[slot].blue += blue * weight
        }
        guard let best = groups.max(by: { $0.weight < $1.weight }), best.weight > 0 else { return nil }
        return ArtworkTint(red: best.red / best.weight, green: best.green / best.weight, blue: best.blue / best.weight)
    }
}

extension View {
    /// Keeps `tint` at the colour of `image`, read off the main actor. Between two covers the last colour stays, and goes
    /// only if no other follows.
    func artworkTint(of image: UIImage?, into tint: Binding<ArtworkTint?>?) -> some View {
        modifier(ArtworkTintReader(image: image, tint: tint))
    }
}

private struct ArtworkTintReader: ViewModifier {
    let image: UIImage?
    let tint: Binding<ArtworkTint?>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.task(id: image.map(ObjectIdentifier.init)) {
            guard let tint else { return }
            var found: ArtworkTint?
            if let image {
                found = await Task.detached(priority: .userInitiated) { ArtworkTint.leading(in: image) }.value
            } else {
                try? await Task.sleep(for: .milliseconds(400))
            }
            guard !Task.isCancelled, tint.wrappedValue != found else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) {
                tint.wrappedValue = found
            }
        }
    }
}
