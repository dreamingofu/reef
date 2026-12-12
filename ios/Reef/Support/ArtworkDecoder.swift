import ImageIO
import UIKit

/// Turns downloaded cover bytes into an image no bigger than the view needs. ImageIO reads the header first and
/// draws a thumbnail straight from the encoded data, so a large cover is never decoded at full size; both run off
/// the main actor.
enum ArtworkDecoder {
    /// Larger sources (by pixel count) are refused before anything is drawn.
    static let maxSourcePixels = 40_000_000

    /// The image at most `maxPixelSize` on its longer side (never enlarged), or nil for bytes that aren't one
    /// complete image of a sane size.
    @concurrent
    static func decode(_ data: Data, maxPixelSize: Int) async -> UIImage? {
        guard maxPixelSize > 0, let (source, longerSide) = imageSource(data) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixelSize, longerSide),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    /// Whether `data` is one complete image of a sane size (read from its header; nothing is drawn).
    @concurrent
    static func isImage(_ data: Data) async -> Bool {
        imageSource(data) != nil
    }

    /// What one decoded image costs in memory.
    static func cost(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
    }

    private static func imageSource(_ data: Data) -> (CGImageSource, Int)? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else { return nil }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixels <= maxSourcePixels, isWhole(data, type: CGImageSourceGetType(source)) else {
            return nil
        }
        return (source, max(width, height))
    }

    /// ImageIO draws a cut-off download (the rest gray); the common formats' end markers tell it apart. Some
    /// encoders pad after the marker, so it is looked for near the end.
    private static func isWhole(_ data: Data, type: CFString?) -> Bool {
        switch type as String? {
        case "public.png":
            // The IEND chunk type and its fixed CRC.
            return contains(Array(data.suffix(64)), [0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])
        case "public.jpeg":
            // End of image.
            return contains(Array(data.suffix(4096)), [0xFF, 0xD9])
        case "com.compuserve.gif":
            return data.last == 0x3B
        case "org.webmproject.webp":
            // RIFF size: the bytes after the first eight, all present.
            guard data.count >= 12 else { return false }
            let size = data.prefix(8).suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
            return size + 8 <= data.count
        default:
            return true
        }
    }

    private static func contains(_ bytes: [UInt8], _ marker: [UInt8]) -> Bool {
        guard bytes.count >= marker.count else { return false }
        return (0...(bytes.count - marker.count)).contains { bytes[$0..<($0 + marker.count)].elementsEqual(marker) }
    }
}
