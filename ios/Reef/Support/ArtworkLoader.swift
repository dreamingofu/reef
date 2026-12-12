import Observation
import UIKit

/// Who waits for a cover or a Spotify lookup: a view on screen, or a guess about what shows next.
enum ArtworkPriority: Sendable {
    case visible
    case speculative
}

/// Loads cover art through the app's transport (so fixtures never reach the network). One per app.
///
/// Two layers: the encoded bytes (fetched once per URL however many views and sizes want it, and kept on disk when
/// there is a disk cache) and the decoded images (one per URL and pixel size, the most recently used kept in memory
/// within a count and byte budget). A small image is never the answer where a larger one was asked for; `preview` gives
/// one to show meanwhile.
///
/// Downloads wait in one queue: views first, then guesses about what shows next, which only run while the network is
/// nearly idle. A queued download nobody waits for any more is dropped; one already running finishes for the cache. An
/// image is handed over as soon as it is decoded; its bytes go to disk afterwards.
///
/// Everything is keyed by the server too (`namespace`), and `serverDidChange` starts a new `epoch`: downloads still
/// running for the old server finish (their bytes may still be stored under the old server's key) but never fill the
/// new epoch's memory, queued ones are dropped, and views compare epochs before showing what they awaited.
@MainActor
@Observable
final class ArtworkLoader {
    struct Limits: Sendable {
        let maxImages: Int
        let maxImageBytes: Int
        let maxResponseBytes: Int
        /// Downloads at once.
        var maxDownloads = 6
        /// A guess starts only while fewer downloads than this run.
        var maxSpeculativeDownloads = 2
        /// Guesses waiting; past that they are not taken.
        var maxQueuedGuesses = 32
        /// Bytes waiting to be written to disk; past that a cover is shown but not kept.
        var maxUnwrittenBytes = 24 << 20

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

    private enum Download: Sendable {
        case image(Fetched)
        /// The host says there is no such image (404, 410).
        case gone
        case failed
    }

    private struct Fetched: Sendable {
        let data: Data
        let mayStore: Bool
    }

    /// A shared load; `id` tells it from a later one for the same key.
    private struct Load<Value: Sendable> {
        let id: Int
        let task: Task<Value, Never>
    }

    /// A download waiting for its turn (true) or to be dropped (false).
    private struct Ticket {
        let source: Source
        let turn: CheckedContinuation<Bool, Never>
    }

    /// Advances on every server change (A → B → A included). Views reload when it does.
    private(set) var epoch = 0
    private let transport: any HTTPTransport
    private let disk: ArtworkDiskCache?
    private let limits: Limits
    @ObservationIgnored private var server: ServerAddress?
    @ObservationIgnored private var namespace: String
    @ObservationIgnored private var memory: [Variant: UIImage] = [:]
    @ObservationIgnored private var costs: [Variant: Int] = [:]
    @ObservationIgnored private var order: [Variant] = []
    @ObservationIgnored private var memoryBytes = 0
    @ObservationIgnored private var fetches: [Source: Load<Fetched?>] = [:]
    @ObservationIgnored private var decodes: [Variant: Load<UIImage?>] = [:]
    /// Who waits for each source, by caller.
    @ObservationIgnored private var wants: [Source: [Int: ArtworkPriority]] = [:]
    @ObservationIgnored private var queue: [Ticket] = []
    /// Downloads running, across epochs.
    @ObservationIgnored private var running = 0
    /// Downloaded bytes on their way to disk, by entry name: another size is decoded from these meanwhile.
    @ObservationIgnored private var unwritten: [String: Data] = [:]
    /// Sources whose host said there is no such image, since the last server change.
    @ObservationIgnored private var gone: Set<Source> = []
    @ObservationIgnored private var lastID = 0

    init(transport: any HTTPTransport, server: ServerAddress? = nil, disk: ArtworkDiskCache? = nil,
         limits: Limits = Limits()) {
        self.transport = transport
        self.disk = disk
        self.limits = limits
        self.server = server
        namespace = Self.namespace(of: server)
        if let disk {
            // One trim at launch; stores trim again only when over budget.
            Task { await disk.trim() }
        }
    }

    /// The server changed: forget its images and loads; views asking again start a fresh load.
    func serverDidChange(to server: ServerAddress) {
        epoch += 1
        self.server = server
        namespace = Self.namespace(of: server)
        memory = [:]
        costs = [:]
        order = []
        memoryBytes = 0
        fetches = [:]
        decodes = [:]
        wants = [:]
        gone = []
        let dropped = queue
        queue = []
        for ticket in dropped {
            ticket.turn.resume(returning: false)
        }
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

    /// The largest image of the same art in memory that is too small for `pixels` (a row's cover for its page), to
    /// show until `image(for:pixels:)` has the right one.
    func preview(_ url: URL, pixels: Int) -> UIImage? {
        let pixels = ArtworkPixels.bucket(pixels)
        guard pixels > 0, ArtworkSource.isFetchable(url) else { return nil }
        let urls = [url] + (server.map { ArtworkSource.otherSizes(of: url, server: $0.baseURL) } ?? [])
        var sources = Set<Source>()
        for url in urls {
            // A provider's small and large copies are the same art too.
            for step in [ArtworkPixels.steps[0], ArtworkPixels.steps[ArtworkPixels.steps.count - 1]] {
                sources.insert(variant(url, pixels: step).source)
            }
        }
        let best = memory.keys.filter { $0.pixels < pixels && sources.contains($0.source) }
            .max { $0.pixels < $1.pixels }
        return best.flatMap { memory[$0] }
    }

    /// Whether the host answered that it has no such image, rather than just failing to answer.
    func isGone(_ url: URL, pixels: Int) -> Bool {
        gone.contains(variant(url, pixels: ArtworkPixels.bucket(pixels)).source)
    }

    /// The image, at most `pixels` on its longer side, or nil when it can't be had (a missing cover is normal: the
    /// view keeps its placeholder). Cancelling the caller drops its download if it is still queued and nobody else waits
    /// for it.
    func image(for url: URL, pixels: Int = ArtworkPixels.standard,
               priority: ArtworkPriority = .visible) async -> UIImage? {
        let pixels = ArtworkPixels.bucket(pixels)
        guard pixels > 0, ArtworkSource.isFetchable(url) else { return nil }
        let variant = variant(url, pixels: pixels)
        if let image = memory[variant] {
            touch(variant)
            return image
        }
        guard !Task.isCancelled else { return nil }
        if priority == .speculative, fetches[variant.source] == nil, queuedGuesses >= limits.maxQueuedGuesses {
            return nil
        }
        lastID += 1
        let caller = lastID
        let epoch = epoch
        wants[variant.source, default: [:]][caller] = priority
        // A guess a view now waits for may start at once.
        pump()
        let decoding = decode(variant, given: url)
        let image = await withTaskCancellationHandler {
            await decoding.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stopWanting(variant.source, caller: caller, epoch: epoch)
            }
        }
        stopWanting(variant.source, caller: caller, epoch: epoch)
        return image
    }

    // MARK: - Loading

    private func variant(_ url: URL, pixels: Int) -> Variant {
        let effective = ArtworkSource.effectiveURL(for: url, pixels: pixels, server: server?.baseURL)
        return Variant(source: Source(namespace: namespace, url: effective), pixels: pixels)
    }

    /// The shared decode of one size: bytes on their way to disk, then the disk (an entry that doesn't decode is removed
    /// and fetched again), then the network. A `given` URL asked for smaller may have its larger copy on disk.
    private func decode(_ variant: Variant, given url: URL) -> Task<UIImage?, Never> {
        if let load = decodes[variant] {
            return load.task
        }
        lastID += 1
        let id = lastID
        let epoch = epoch
        let disk = disk
        let source = variant.source
        var names = [ArtworkDiskCache.entryName(namespace: source.namespace, url: source.url)]
        if url != source.url, let server, ArtworkSource.otherSizes(of: url, server: server.baseURL).contains(source.url) {
            names.append(ArtworkDiskCache.entryName(namespace: source.namespace, url: url))
        }
        let task = Task { [weak self] () -> UIImage? in
            var image: UIImage?
            if let disk {
                for name in names where image == nil {
                    if let data = self?.unwritten[name] {
                        image = await ArtworkDecoder.decode(data, maxPixelSize: variant.pixels)
                    } else if let data = await disk.data(named: name) {
                        image = await ArtworkDecoder.decode(data, maxPixelSize: variant.pixels)
                        if image == nil {
                            await disk.remove(named: name)
                        }
                    }
                }
            }
            if image == nil, let fetched = await self?.fetch(source, epoch: epoch).value {
                image = await ArtworkDecoder.decode(fetched.data, maxPixelSize: variant.pixels)
            }
            self?.decoded(variant, id: id, image: image, epoch: epoch)
            return image
        }
        decodes[variant] = Load(id: id, task: task)
        return task
    }

    private func decoded(_ variant: Variant, id: Int, image: UIImage?, epoch: Int) {
        guard epoch == self.epoch else { return }
        if decodes[variant]?.id == id {
            decodes[variant] = nil
        }
        if let image {
            remember(image, for: variant)
        }
    }

    /// The shared download of one source; its bytes go to disk afterwards when the server lets clients keep them.
    private func fetch(_ source: Source, epoch: Int) -> Task<Fetched?, Never> {
        if epoch == self.epoch, let load = fetches[source] {
            return load.task
        }
        lastID += 1
        let id = lastID
        let transport = transport
        let limit = limits.maxResponseBytes
        let task = Task { [weak self] () -> Fetched? in
            guard await self?.turn(of: source, epoch: epoch) == true else { return nil }
            let download = await Self.download(source.url, transport: transport, limit: limit)
            self?.finished(source, id: id, download: download, epoch: epoch)
            guard case .image(let fetched) = download else { return nil }
            return fetched
        }
        if epoch == self.epoch {
            fetches[source] = Load(id: id, task: task)
        }
        return task
    }

    nonisolated private static func download(_ url: URL, transport: any HTTPTransport, limit: Int) async -> Download {
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await transport.artworkData(for: request, limit: limit) else { return .failed }
        if response.statusCode == 404 || response.statusCode == 410 { return .gone }
        guard (200..<300).contains(response.statusCode), await ArtworkDecoder.isImage(data) else { return .failed }
        let cacheControl = response.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
        return .image(Fetched(data: data, mayStore: !cacheControl.contains("no-store")))
    }

    private func finished(_ source: Source, id: Int, download: Download, epoch: Int) {
        running -= 1
        if epoch == self.epoch, fetches[source]?.id == id {
            fetches[source] = nil
        }
        switch download {
        case .image(let fetched):
            if epoch == self.epoch { gone.remove(source) }
            if fetched.mayStore { store(fetched.data, for: source) }
        case .gone:
            if epoch == self.epoch { gone.insert(source) }
        case .failed:
            break
        }
        pump()
    }

    /// Writes one cover to disk behind the views' backs, unless too much is waiting already.
    private func store(_ data: Data, for source: Source) {
        guard let disk else { return }
        let name = ArtworkDiskCache.entryName(namespace: source.namespace, url: source.url)
        let waiting = unwritten.values.reduce(0) { $0 + $1.count }
        guard unwritten[name] == nil, waiting + data.count <= limits.maxUnwrittenBytes else { return }
        unwritten[name] = data
        Task(priority: .utility) { [weak self] in
            await disk.store(data, named: name)
            self?.unwritten[name] = nil
        }
    }

    // MARK: - Queue

    /// Waits for a place among the running downloads; false when nobody wants `source` any more.
    private func turn(of source: Source, epoch: Int) async -> Bool {
        guard epoch == self.epoch else { return false }
        guard wants[source] != nil else {
            forgetLoads(of: source)
            return false
        }
        return await withCheckedContinuation { continuation in
            queue.append(Ticket(source: source, turn: continuation))
            pump()
        }
    }

    /// Starts queued downloads while there is room: the oldest a view waits for, else (nearly idle) the oldest guess.
    private func pump() {
        while running < limits.maxDownloads, let index = nextTicket() {
            running += 1
            queue.remove(at: index).turn.resume(returning: true)
        }
    }

    private func nextTicket() -> Int? {
        if let index = queue.firstIndex(where: { isWantedByAView($0.source) }) { return index }
        return running < limits.maxSpeculativeDownloads && !queue.isEmpty ? 0 : nil
    }

    private func isWantedByAView(_ source: Source) -> Bool {
        wants[source]?.values.contains(.visible) ?? false
    }

    private var queuedGuesses: Int {
        queue.count { !isWantedByAView($0.source) }
    }

    /// A caller got its answer or left. A queued download nobody waits for is dropped, so asking again starts afresh.
    private func stopWanting(_ source: Source, caller: Int, epoch: Int) {
        guard epoch == self.epoch, wants[source]?.removeValue(forKey: caller) != nil, wants[source]?.isEmpty == true
        else { return }
        wants[source] = nil
        guard let index = queue.firstIndex(where: { $0.source == source }) else { return }
        forgetLoads(of: source)
        queue.remove(at: index).turn.resume(returning: false)
    }

    private func forgetLoads(of source: Source) {
        fetches[source] = nil
        decodes = decodes.filter { $0.key.source != source }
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
