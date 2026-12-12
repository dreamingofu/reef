import Observation
import UIKit

/// Loads cover art through the app's transport (so fixtures never reach the network). One per app.
///
/// Two layers: the encoded bytes (fetched once per URL however many views and sizes want it, and kept on disk when
/// there is a disk cache) and the decoded images (one per URL and pixel size, the most recently used kept in memory
/// within a count and byte budget). A small image is never shown where a larger one was asked for.
///
/// Everything is keyed by the server too (`namespace`), and `serverDidChange` starts a new `epoch`: loads still
/// running for the old server finish (their bytes may still be stored under the old server's key) but never fill the
/// new epoch's memory, and views compare epochs before showing what they awaited.
@MainActor
@Observable
final class ArtworkLoader {
    struct Limits: Sendable {
        let maxImages: Int
        let maxImageBytes: Int
        let maxResponseBytes: Int

        init(maxImages: Int = 200, maxImageBytes: Int = 32 << 20, maxResponseBytes: Int = 8 << 20) {
            self.maxImages = max(maxImages, 1)
            self.maxImageBytes = max(maxImageBytes, 1)
            self.maxResponseBytes = max(maxResponseBytes, 1)
        }
    }

    /// One image URL as asked of one server.
    private struct Source: Hashable {
        let namespace: String
        let url: URL
    }

    /// One decoded size of a source.
    private struct Variant: Hashable {
        let source: Source
        let pixels: Int
    }

    private struct Fetched: Sendable {
        let data: Data
        let mayStore: Bool
    }

    /// Advances on every server change (A → B → A included). Views reload when it does.
    private(set) var epoch = 0
    private let transport: any HTTPTransport
    private let disk: ArtworkDiskCache?
    private let limits: Limits
    @ObservationIgnored private var namespace: String
    @ObservationIgnored private var memory: [Variant: UIImage] = [:]
    @ObservationIgnored private var costs: [Variant: Int] = [:]
    @ObservationIgnored private var order: [Variant] = []
    @ObservationIgnored private var memoryBytes = 0
    @ObservationIgnored private var fetches: [Source: Task<Fetched?, Never>] = [:]
    @ObservationIgnored private var decodes: [Variant: Task<UIImage?, Never>] = [:]

    init(transport: any HTTPTransport, server: ServerAddress? = nil, disk: ArtworkDiskCache? = nil,
         limits: Limits = Limits()) {
        self.transport = transport
        self.disk = disk
        self.limits = limits
        namespace = Self.namespace(of: server)
        if let disk {
            // One trim at launch; stores trim again only when over budget.
            Task { await disk.trim() }
        }
    }

    /// The server changed: forget its images and loads; views asking again start a fresh load.
    func serverDidChange(to server: ServerAddress) {
        epoch += 1
        namespace = Self.namespace(of: server)
        memory = [:]
        costs = [:]
        order = []
        memoryBytes = 0
        fetches = [:]
        decodes = [:]
    }

    /// An image already in memory at least `pixels` big, if any.
    func cached(_ url: URL, pixels: Int = ArtworkPixels.standard) -> UIImage? {
        let pixels = ArtworkPixels.bucket(pixels)
        guard pixels > 0, ArtworkSource.isFetchable(url) else { return nil }
        for step in ArtworkPixels.steps where step >= pixels {
            let variant = variant(url, pixels: step)
            if let image = memory[variant] {
                touch(variant)
                return image
            }
        }
        return nil
    }

    /// The image, at most `pixels` on its longer side, or nil when it can't be had (a missing cover is normal: the
    /// view keeps its placeholder).
    func image(for url: URL, pixels: Int = ArtworkPixels.standard) async -> UIImage? {
        let pixels = ArtworkPixels.bucket(pixels)
        guard pixels > 0, ArtworkSource.isFetchable(url) else { return nil }
        let variant = variant(url, pixels: pixels)
        if let image = memory[variant] {
            touch(variant)
            return image
        }
        return await decode(variant).value
    }

    // MARK: - Loading

    private func variant(_ url: URL, pixels: Int) -> Variant {
        Variant(source: Source(namespace: namespace, url: ArtworkSource.effectiveURL(for: url, pixels: pixels)),
                pixels: pixels)
    }

    /// The shared decode of one size: disk first (an entry that doesn't decode is removed and fetched again),
    /// then the network. It runs to the end even when every view awaiting it went away.
    private func decode(_ variant: Variant) -> Task<UIImage?, Never> {
        if let task = decodes[variant] {
            return task
        }
        let epoch = epoch
        let disk = disk
        let name = ArtworkDiskCache.entryName(namespace: variant.source.namespace, url: variant.source.url)
        let task = Task { [weak self] () -> UIImage? in
            var image: UIImage?
            if let disk, let data = await disk.data(named: name) {
                image = await ArtworkDecoder.decode(data, maxPixelSize: variant.pixels)
                if image == nil {
                    await disk.remove(named: name)
                }
            }
            if image == nil, let fetched = await self?.fetch(variant.source, epoch: epoch).value {
                image = await ArtworkDecoder.decode(fetched.data, maxPixelSize: variant.pixels)
            }
            self?.decoded(variant, image: image, epoch: epoch)
            return image
        }
        decodes[variant] = task
        return task
    }

    private func decoded(_ variant: Variant, image: UIImage?, epoch: Int) {
        guard epoch == self.epoch else { return }
        decodes[variant] = nil
        if let image {
            remember(image, for: variant)
        }
    }

    /// The shared download of one source, stored on disk when it is an image the server lets clients keep.
    private func fetch(_ source: Source, epoch: Int) -> Task<Fetched?, Never> {
        if epoch == self.epoch, let task = fetches[source] {
            return task
        }
        let transport = transport
        let disk = disk
        let limit = limits.maxResponseBytes
        let task = Task { [weak self] () -> Fetched? in
            let fetched = await Self.download(source.url, transport: transport, limit: limit)
            if let fetched, fetched.mayStore, let disk {
                await disk.store(fetched.data,
                                 named: ArtworkDiskCache.entryName(namespace: source.namespace, url: source.url))
            }
            self?.fetched(source, epoch: epoch)
            return fetched
        }
        if epoch == self.epoch {
            fetches[source] = task
        }
        return task
    }

    private func fetched(_ source: Source, epoch: Int) {
        guard epoch == self.epoch else { return }
        fetches[source] = nil
    }

    nonisolated private static func download(_ url: URL, transport: any HTTPTransport, limit: Int) async -> Fetched? {
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await transport.artworkData(for: request, limit: limit),
              (200..<300).contains(response.statusCode),
              await ArtworkDecoder.isImage(data)
        else { return nil }
        let cacheControl = response.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
        return Fetched(data: data, mayStore: !cacheControl.contains("no-store"))
    }

    // MARK: - Memory

    private func remember(_ image: UIImage, for variant: Variant) {
        let cost = ArtworkDecoder.cost(of: image)
        guard cost <= limits.maxImageBytes else { return }
        forget(variant)
        memory[variant] = image
        costs[variant] = cost
        order.append(variant)
        memoryBytes += cost
        while order.count > limits.maxImages || memoryBytes > limits.maxImageBytes, let oldest = order.first {
            forget(oldest)
        }
    }

    private func touch(_ variant: Variant) {
        guard let index = order.lastIndex(of: variant), index != order.count - 1 else { return }
        order.remove(at: index)
        order.append(variant)
    }

    private func forget(_ variant: Variant) {
        guard memory.removeValue(forKey: variant) != nil else { return }
        memoryBytes -= costs.removeValue(forKey: variant) ?? 0
        order.removeAll { $0 == variant }
    }

    private static func namespace(of server: ServerAddress?) -> String {
        server?.baseURL.absoluteString ?? ""
    }
}
