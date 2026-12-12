import Foundation

/// Which cover URLs the artwork loader may fetch, and the same provider's larger cover when a view needs more
/// pixels than the URL it was given. Only exact, known provider layouts are rewritten; anything else (Reef's own
/// `/api/art` and `/api/cover`, which already carry a size, or any URL with a query, signature or credentials) is
/// fetched as given.
enum ArtworkSource {
    /// http(s) with a host and no user or password: never a file, data or custom-scheme URL.
    static func isFetchable(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil
        else { return false }
        return true
    }

    /// The URL to fetch for a view `pixels` wide.
    static func effectiveURL(for url: URL, pixels: Int) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              let host = components.host?.lowercased()
        else { return url }
        let path = components.percentEncodedPath
        switch host {
        case "i.scdn.co":
            // Spotify album art: the 300 px code becomes the 640 px one (same image hash).
            guard pixels > spotifySmallSide,
                  let match = path.wholeMatch(of: #/\/image\/ab67616d00001e02(?<hash>[0-9a-f]{24})/#)
            else { return url }
            components.percentEncodedPath = "/image/ab67616d0000b273" + match.output.hash
        case "cdn-images.dzcdn.net":
            // Deezer covers carry their size in the file name; anything under 1000 px is asked for at 1000.
            let cover = #/
                \/images\/cover\/ (?<hash>[0-9a-f]{32}) \/
                (?<width>[0-9]{2,4}) x (?<height>[0-9]{2,4}) (?<rest>-[0-9]{1,6}-[0-9]{1,3}-[0-9]-[0-9]\.jpg)
                /#
            guard let match = path.wholeMatch(of: cover),
                  let width = Int(match.output.width), let height = Int(match.output.height),
                  width < deezerLargeSide || height < deezerLargeSide, pixels > min(width, height)
            else { return url }
            components.percentEncodedPath = "/images/cover/\(match.output.hash)/\(deezerLargeSide)x\(deezerLargeSide)"
                + match.output.rest
        default:
            return url
        }
        return components.url ?? url
    }

    private static let spotifySmallSide = 300
    private static let deezerLargeSide = 1000
}

/// The pixel sizes covers are decoded at: a view asks for its side times the screen scale, rounded up to one of a
/// few steps so nearby sizes share one decoded image.
enum ArtworkPixels {
    static let steps = [64, 128, 192, 256, 384, 512, 768, 1024, 1536]
    /// What a caller that doesn't know its size gets.
    static let standard = 1024

    /// The step for `pixels`; 0 when there is nothing to draw.
    static func bucket(_ pixels: Int) -> Int {
        guard pixels > 0 else { return 0 }
        return steps.first { $0 >= pixels } ?? steps[steps.count - 1]
    }

    /// The step for a view `side` points wide on a `scale`x screen; 0 for an empty, infinite or NaN size.
    static func bucket(side: CGFloat, scale: CGFloat) -> Int {
        let product = side * scale
        guard product.isFinite, product > 0 else { return 0 }
        return bucket(Int(min(product.rounded(.up), CGFloat(steps[steps.count - 1]))))
    }
}
