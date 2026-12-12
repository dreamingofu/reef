import Darwin
import Foundation
import Synchronization
import Testing
import UIKit
@testable import Reef

/// The artwork loader and its caches: decoded size follows the request, one download per URL, covers kept on disk
/// across launches and offline, a private folder nothing outside the cache can redirect, and no answer for an old
/// server landing after the server changed.
@MainActor
struct ArtworkCacheTests {
    private static let serverA = ServerAddress("http://a.test:5274")!
    private static let serverB = ServerAddress("http://b.test:5274")!
    private static let remote = URL(string: "https://img.test/cover.png")!

    // MARK: Decoding

    @Test func eachSizeIsDecodedFromOneDownloadAndASmallImageNeverStandsInForALargeOne() async throws {
        let server = ImageServer()
        server.serve(Self.remote, Self.png(width: 1000, height: 500))
        let folder = TemporaryFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.cache))
        let loader = ArtworkLoader(transport: server, server: Self.serverA, disk: disk)

        let small = try #require(await loader.image(for: Self.remote, pixels: 100))
        let smallPixels = try #require(small.cgImage)
        #expect(smallPixels.width == 128)
        #expect(smallPixels.height == 64)
        #expect(ArtworkDecoder.cost(of: small) == smallPixels.bytesPerRow * smallPixels.height)
        #expect(loader.cached(Self.remote, pixels: 600) == nil)

        let large = try #require(await loader.image(for: Self.remote, pixels: 600))
        #expect(large.cgImage?.width == 768)
        #expect(large.cgImage?.height == 384)
        // Never enlarged past the source.
        let full = try #require(await loader.image(for: Self.remote, pixels: 1536))
        #expect(full.cgImage?.width == 1000)
        // A smaller request may use a larger decoded image; the bytes were fetched once (then read from disk).
        #expect(loader.cached(Self.remote, pixels: 100) != nil)
        #expect(server.requests.count == 1)
    }

    @Test func memoryKeepsTheMostRecentImagesWithinCountAndBytes() async throws {
        let server = ImageServer()
        let urls = (0..<3).map { URL(string: "https://img.test/\($0).png")! }
        for url in urls {
            server.serve(url, Self.png(width: 64, height: 64))
        }
        let byCount = ArtworkLoader(transport: server, limits: ArtworkLoader.Limits(maxImages: 2))
        for url in urls {
            #expect(await byCount.image(for: url, pixels: 64) != nil)
        }
        #expect(byCount.cached(urls[0], pixels: 64) == nil)
        #expect(byCount.cached(urls[1], pixels: 64) != nil)
        #expect(byCount.cached(urls[2], pixels: 64) != nil)

        let one = try #require(await byCount.image(for: urls[2], pixels: 64))
        let byBytes = ArtworkLoader(transport: server,
                                    limits: ArtworkLoader.Limits(maxImageBytes: ArtworkDecoder.cost(of: one) * 2 - 1))
        for url in urls {
            #expect(await byBytes.image(for: url, pixels: 64) != nil)
        }
        #expect(byBytes.cached(urls[1], pixels: 64) == nil)
        #expect(byBytes.cached(urls[2], pixels: 64) != nil)
    }

    @Test func manyViewsOfOneCoverShareOneDownloadEvenWhenSomeGoAway() async {
        let gate = GatedTransport()
        let loader = ArtworkLoader(transport: gate, server: Self.serverA)
        let views = (0..<6).map { index in
            Task { await loader.image(for: Self.remote, pixels: index < 3 ? 128 : 768) }
        }
        #expect(await gate.waitForRequests(1))
        for _ in 0..<50 { await Task.yield() }
        views[0].cancel()
        views[3].cancel()
        #expect(gate.requests.count == 1)
        #expect(gate.succeed(host: "img.test", path: "/cover.png", data: Self.png(width: 1000, height: 1000)))
        for (index, view) in views.enumerated() {
            let image = await view.value
            #expect(image?.cgImage?.width == (index < 3 ? 128 : 768))
        }
        #expect(gate.requests.count == 1)
    }

    @Test func bytesThatAreNotOneWholeImageOrTooBigAreRefused() async {
        let server = ImageServer()
        let png = Self.png(width: 200, height: 200)
        let truncated = URL(string: "https://img.test/truncated.png")!
        let text = URL(string: "https://img.test/text.png")!
        server.serve(truncated, png.prefix(png.count / 2))
        server.serve(text, Data("<html>not found</html>".utf8))
        server.serve(Self.remote, png)
        let loader = ArtworkLoader(transport: server)
        #expect(await loader.image(for: truncated, pixels: 128) == nil)
        #expect(await loader.image(for: text, pixels: 128) == nil)

        let small = ArtworkLoader(transport: server, limits: ArtworkLoader.Limits(maxResponseBytes: png.count - 1))
        #expect(await small.image(for: Self.remote, pixels: 128) == nil)
        #expect(await loader.image(for: Self.remote, pixels: 128) != nil)
    }

    @Test func onlyPlainHTTPImageURLsAreFetched() async {
        let server = ImageServer()
        let loader = ArtworkLoader(transport: server)
        let refused = [
            URL(fileURLWithPath: "/etc/hosts"),
            URL(string: "data:image/png;base64,iVBORw0KGgo=")!,
            URL(string: "ftp://img.test/cover.png")!,
            URL(string: "https://user:secret@img.test/cover.png")!,
            URL(string: "reef://cover")!,
        ]
        for url in refused {
            #expect(await loader.image(for: url, pixels: 128) == nil)
            #expect(loader.cached(url, pixels: 128) == nil)
        }
        #expect(server.requests.isEmpty)
    }

    // MARK: Provider sizes

    @Test func onlyKnownProviderCoversAreAskedForLarger() {
        let hash = "0123456789abcdef01234567"
        let spotify = URL(string: "https://i.scdn.co/image/ab67616d00001e02\(hash)")!
        #expect(ArtworkSource.effectiveURL(for: spotify, pixels: 768).absoluteString
            == "https://i.scdn.co/image/ab67616d0000b273\(hash)")
        #expect(ArtworkSource.effectiveURL(for: spotify, pixels: 256) == spotify)

        let deezerHash = "0123456789abcdef0123456789abcdef"
        let deezer = URL(string: "https://cdn-images.dzcdn.net/images/cover/\(deezerHash)/250x250-000000-80-0-0.jpg")!
        #expect(ArtworkSource.effectiveURL(for: deezer, pixels: 768).absoluteString
            == "https://cdn-images.dzcdn.net/images/cover/\(deezerHash)/1000x1000-000000-80-0-0.jpg")
        #expect(ArtworkSource.effectiveURL(for: deezer, pixels: 192) == deezer)

        let untouched = [
            URL(string: "https://cdn-images.dzcdn.net/images/cover/\(deezerHash)/1400x1400-000000-80-0-0.jpg")!,
            URL(string: "https://i.scdn.co/image/ab67616d00001e02\(hash)?sig=abc")!,
            URL(string: "https://i.scdn.co/image/ab67616d00001e02\(hash)#x")!,
            URL(string: "https://i.scdn.co:8443/image/ab67616d00001e02\(hash)")!,
            URL(string: "http://i.scdn.co/image/ab67616d00001e02\(hash)")!,
            URL(string: "https://i.scdn.co/image/ab67616d00001e02\(hash)00")!,
            URL(string: "https://evil.test/image/ab67616d00001e02\(hash)")!,
            URL(string: "https://lh3.googleusercontent.com/abc=w120-h120")!,
            URL(string: "http://a.test:5274/api/art/aaaaaaaaaa1?size=160")!,
        ]
        for url in untouched {
            #expect(ArtworkSource.effectiveURL(for: url, pixels: 1536) == url)
        }
    }

    @Test func aLargeViewOfASmallSpotifyCoverFetchesTheLargerOne() async {
        let hash = "0123456789abcdef01234567"
        let small = URL(string: "https://i.scdn.co/image/ab67616d00001e02\(hash)")!
        let large = URL(string: "https://i.scdn.co/image/ab67616d0000b273\(hash)")!
        let server = ImageServer()
        server.serve(small, Self.png(width: 300, height: 300))
        server.serve(large, Self.png(width: 640, height: 640))
        let loader = ArtworkLoader(transport: server)
        #expect(await loader.image(for: small, pixels: 128)?.cgImage?.width == 128)
        #expect(await loader.image(for: small, pixels: 600)?.cgImage?.width == 640)
        #expect(server.requests == [small, large])
    }

    // MARK: Disk

    @Test func coversOnDiskShowOfflineAfterTheAppRestarts() async throws {
        let server = ImageServer()
        server.serve(Self.remote, Self.png(width: 300, height: 300))
        let folder = TemporaryFolder()
        defer { folder.remove() }
        let firstDisk = try #require(ArtworkDiskCache(directory: folder.cache))
        let first = ArtworkLoader(transport: server, server: Self.serverA, disk: firstDisk)
        #expect(await first.image(for: Self.remote, pixels: 256) != nil)
        #expect(await first.image(for: Self.remote, pixels: 256) != nil)
        #expect(server.requests.count == 1)
        // The cover shows before it is written: the app restarts once it is on disk.
        let name = ArtworkDiskCache.entryName(namespace: Self.serverA.baseURL.absoluteString, url: Self.remote)
        #expect(await Self.eventually { await firstDisk.data(named: name) != nil })

        server.offline = true
        let relaunchedDisk = try #require(ArtworkDiskCache(directory: folder.cache))
        let relaunched = ArtworkLoader(transport: server, server: Self.serverA, disk: relaunchedDisk)
        #expect(await relaunched.image(for: Self.remote, pixels: 256)?.cgImage?.width == 256)
        #expect(server.requests.count == 1)
        // Another server's covers are its own, even at the same URL.
        relaunched.serverDidChange(to: Self.serverB)
        #expect(await relaunched.image(for: Self.remote, pixels: 256) == nil)
        relaunched.serverDidChange(to: Self.serverA)
        #expect(await relaunched.image(for: Self.remote, pixels: 256) != nil)
    }

    @Test func aStoredCoverThatNoLongerDecodesIsReplacedOnline() async throws {
        let server = ImageServer()
        server.serve(Self.remote, Self.png(width: 300, height: 300))
        let folder = TemporaryFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.cache))
        let name = ArtworkDiskCache.entryName(namespace: Self.serverA.baseURL.absoluteString, url: Self.remote)
        let other = ArtworkDiskCache.entryName(namespace: Self.serverA.baseURL.absoluteString,
                                               url: URL(string: "https://img.test/other.png")!)
        await disk.store(Data("garbage".utf8), named: name)
        await disk.store(Data("someone else's entry".utf8), named: other)

        let loader = ArtworkLoader(transport: server, server: Self.serverA, disk: disk)
        #expect(await loader.image(for: Self.remote, pixels: 256) != nil)
        #expect(server.requests.count == 1)
        #expect(await Self.eventually { await disk.data(named: name) != nil })
        let repaired = try #require(await disk.data(named: name))
        #expect(await ArtworkDecoder.isImage(repaired))
        #expect(await disk.data(named: other) == Data("someone else's entry".utf8))

        // Offline, a broken entry is dropped and the placeholder stays.
        await disk.store(Data("garbage".utf8), named: name)
        server.offline = true
        let offline = ArtworkLoader(transport: server, server: Self.serverA, disk: disk)
        #expect(await offline.image(for: Self.remote, pixels: 256) == nil)
        #expect(await disk.data(named: name) == nil)
    }

    @Test func aCoverTheServerSaysNotToStoreIsShownButNotKept() async throws {
        let server = ImageServer()
        server.serve(Self.remote, Self.png(width: 64, height: 64), headers: ["Cache-Control": "private, no-store"])
        let folder = TemporaryFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.cache))
        let loader = ArtworkLoader(transport: server, server: Self.serverA, disk: disk)
        #expect(await loader.image(for: Self.remote, pixels: 64) != nil)
        let name = ArtworkDiskCache.entryName(namespace: Self.serverA.baseURL.absoluteString, url: Self.remote)
        #expect(await disk.data(named: name) == nil)
        #expect(folder.entries(in: folder.cache).isEmpty)
    }

    @Test func entriesExpireByStoreTimeAndTheOldestGoFirst() async throws {
        let folder = TemporaryFolder()
        defer { folder.remove() }
        let clock = TestClock()
        let names = (0..<4).map { Self.entryName($0) }

        let now: @Sendable () -> Date = { clock.now }
        let byCount = try #require(ArtworkDiskCache(directory: folder.cache, limits: .init(maxObjects: 3), now: now))
        for name in names {
            await byCount.store(Data(repeating: 1, count: 10), named: name)
            clock.advance(1)
        }
        #expect(await byCount.data(named: names[0]) == nil)
        for name in names.dropFirst() {
            #expect(await byCount.data(named: name) != nil)
        }

        let bytesFolder = folder.root.appending(path: "bytes", directoryHint: .isDirectory)
        let bytesLimits = ArtworkDiskCache.Limits(highWaterBytes: 1000, trimTargetBytes: 600)
        let byBytes = try #require(ArtworkDiskCache(directory: bytesFolder, limits: bytesLimits, now: now))
        for name in names.prefix(3) {
            await byBytes.store(Data(repeating: 2, count: 400), named: name)
            clock.advance(1)
        }
        // 1200 bytes passed the 1000 mark: trimmed to at most 600, oldest first.
        #expect(folder.entries(in: bytesFolder) == [names[2]])

        let ageFolder = folder.root.appending(path: "age", directoryHint: .isDirectory)
        let byAge = try #require(ArtworkDiskCache(directory: ageFolder, limits: .init(maxAge: 100), now: now))
        await byAge.store(Data(repeating: 3, count: 10), named: names[0])
        await byAge.store(Data(repeating: 3, count: 10), named: names[1])
        clock.advance(60)
        #expect(await byAge.data(named: names[0]) != nil)
        clock.advance(60)
        // Reading did not make it younger.
        #expect(await byAge.data(named: names[0]) == nil)
        #expect(folder.entries(in: ageFolder) == [names[1]])
        await byAge.trim()
        #expect(folder.entries(in: ageFolder).isEmpty)
    }

    @Test func theFolderAndEntriesArePrivateAndWrittenWhole() async throws {
        let folder = TemporaryFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.cache))
        let name = ArtworkDiskCache.entryName(namespace: "n", url: Self.remote)
        await disk.store(Data(repeating: 7, count: 100), named: name)
        await disk.store(Data(repeating: 8, count: 50), named: name)
        #expect(await disk.data(named: name) == Data(repeating: 8, count: 50))

        #expect(try Self.mode(of: folder.cache) == 0o700)
        #expect(try Self.mode(of: folder.cache.appending(path: name)) == 0o600)
        #expect(try folder.cache.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        // Only the entry: no leftover temporary file, and its name says nothing of the URL.
        #expect(folder.entries(in: folder.cache) == [name])
        #expect(!name.contains("img"))
    }

    @Test func linksPipesAndSecondHardLinksUnderEntryNamesAreNeverReadOrRemoved() async throws {
        let folder = TemporaryFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.cache, limits: .init(maxObjects: 1)))
        let outside = folder.root.appending(path: "outside.png")
        let secret = Self.png(width: 8, height: 8)
        try secret.write(to: outside)
        let names = (0..<3).map { Self.entryName($0) }
        let paths = names.map { folder.cache.appending(path: $0) }
        try FileManager.default.createSymbolicLink(at: paths[0], withDestinationURL: outside)
        try FileManager.default.linkItem(at: outside, to: paths[1])
        #expect(mkfifo(paths[2].path(percentEncoded: false), 0o600) == 0)

        for name in names {
            #expect(await disk.data(named: name) == nil)
            await disk.remove(named: name)
        }
        await disk.trim()
        #expect(Set(folder.entries(in: folder.cache)) == Set(names))
        #expect(try Data(contentsOf: outside) == secret)
    }

    @Test func aFolderThatIsALinkOrIsSwappedAfterOpeningIsNeverWrittenThrough() async throws {
        let folder = TemporaryFolder()
        defer { folder.remove() }
        let elsewhere = folder.root.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let linked = folder.root.appending(path: "linked", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: elsewhere)
        #expect(ArtworkDiskCache(directory: linked) == nil)

        let disk = try #require(ArtworkDiskCache(directory: folder.cache))
        let moved = folder.root.appending(path: "moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: folder.cache, to: moved)
        try FileManager.default.createSymbolicLink(at: folder.cache, withDestinationURL: elsewhere)
        let name = ArtworkDiskCache.entryName(namespace: "n", url: Self.remote)
        await disk.store(Data(repeating: 1, count: 10), named: name)
        #expect(folder.entries(in: elsewhere).isEmpty)
        #expect(folder.entries(in: moved) == [name])
        #expect(await disk.data(named: name) == Data(repeating: 1, count: 10))
    }

    // MARK: Server changes and late answers

    @Test func anAnswerForTheOldServerNeverLandsEvenWhenTheServerComesBack() async {
        let gate = GatedTransport()
        let loader = ArtworkLoader(transport: gate, server: Self.serverA)
        let old = ArtworkSlot()
        let oldShow = Task { await old.show(Self.remote, using: loader, pixels: 256) }
        #expect(await gate.waitForRequests(1))

        loader.serverDidChange(to: Self.serverB)
        loader.serverDidChange(to: Self.serverA)
        #expect(loader.epoch == 2)
        let fresh = ArtworkSlot()
        let freshShow = Task { await fresh.show(Self.remote, using: loader, pixels: 256) }
        // Not shared with the old epoch's load.
        #expect(await gate.waitForRequests(2))

        #expect(gate.succeed(host: "img.test", path: "/cover.png", data: Self.png(width: 10, height: 10)))
        await oldShow.value
        #expect(old.image == nil)
        #expect(loader.cached(Self.remote, pixels: 256) == nil)

        #expect(gate.succeed(host: "img.test", path: "/cover.png", data: Self.png(width: 20, height: 20)))
        await freshShow.value
        #expect(fresh.image?.size == CGSize(width: 20, height: 20))
    }

    @Test func aNewSizeOfTheSameCoverKeepsTheOldOneShowingUntilItArrives() async {
        let gate = GatedTransport()
        let loader = ArtworkLoader(transport: gate)
        let slot = ArtworkSlot()
        let small = Task { await slot.show(Self.remote, using: loader, pixels: 128) }
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "img.test", path: "/cover.png", data: Self.png(width: 1000, height: 1000)))
        await small.value
        #expect(slot.image?.size.width == 128)

        let large = Task { await slot.show(Self.remote, using: loader, pixels: 1024) }
        #expect(await gate.waitForRequests(1))
        #expect(slot.image?.size.width == 128)
        #expect(gate.succeed(host: "img.test", path: "/cover.png", data: Self.png(width: 1000, height: 1000)))
        await large.value
        #expect(slot.image?.size.width == 1000)

        // Another cover clears it at once.
        let other = Task { await slot.show(URL(string: "https://img.test/other.png")!, using: loader, pixels: 128) }
        #expect(await gate.waitForRequests(1))
        #expect(slot.image == nil)
        #expect(gate.fail(host: "img.test", path: "/other.png", status: 404))
        await other.value
        #expect(slot.image == nil)
    }

    @Test func aLockScreenCoverLoadedBeforeTheServerChangedIsDropped() async {
        let gate = GatedTransport()
        let loader = ArtworkLoader(transport: gate, server: Self.serverA)
        let artwork = NowPlayingArtwork(loader: loader)
        let url = URL(string: "http://a.test:5274/api/art/aaaaaaaaaa1?size=600")!
        let delivered = Delivered()

        #expect(artwork.show(url) { _ in delivered.count += 1 } == nil)
        #expect(await gate.waitForRequests(1))
        loader.serverDidChange(to: Self.serverB)
        loader.serverDidChange(to: Self.serverA)
        // The same URL under the new epoch is asked for again, not served by the old load.
        #expect(artwork.show(url) { _ in delivered.count += 1 } == nil)
        #expect(await gate.waitForRequests(2))

        #expect(gate.succeed(host: "a.test", path: "/api/art/aaaaaaaaaa1", data: Self.png(width: 4, height: 4)))
        for _ in 0..<50 { await Task.yield() }
        #expect(delivered.count == 0)
        #expect(artwork.image == nil)

        #expect(gate.succeed(host: "a.test", path: "/api/art/aaaaaaaaaa1", data: Self.png(width: 4, height: 4)))
        #expect(await Self.eventually { delivered.count == 1 })
        #expect(artwork.image != nil)
    }

    // MARK: Transport

    @Test func anOversizedDownloadIsCancelledInsteadOfReadToTheEnd() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndlessImageProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        let transport = URLSessionTransport(session: URLSession(configuration: configuration))
        for path in ["/streamed", "/declared"] {
            let request = URLRequest(url: URL(string: "https://stub.invalid\(path)")!)
            await #expect(throws: ArtworkTooLarge.self) {
                _ = try await transport.artworkData(for: request, limit: 100_000)
            }
            #expect(await Self.eventually { EndlessImageProtocol.stopped(path) == 1 })
        }
    }

    // MARK: Helpers

    private static func png(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private static func entryName(_ index: Int) -> String {
        ArtworkDiskCache.entryName(namespace: "n", url: URL(string: "https://img.test/\(index)")!)
    }

    private static func mode(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int
    }

    private static func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }
}

@MainActor
private final class Delivered {
    var count = 0
}

/// Serves canned images by URL, or nothing at all when offline; remembers every request.
private final class ImageServer: HTTPTransport {
    private struct State {
        var bodies: [URL: (Data, [String: String])] = [:]
        var requests: [URL] = []
        var offline = false
    }

    private let state = Mutex(State())

    var requests: [URL] { state.withLock { $0.requests } }
    var offline: Bool {
        get { state.withLock { $0.offline } }
        set { state.withLock { $0.offline = newValue } }
    }

    func serve(_ url: URL, _ data: Data, headers: [String: String] = [:]) {
        state.withLock { $0.bodies[url] = (data, headers) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let (offline, body) = state.withLock { state in
            state.requests.append(url)
            return (state.offline, state.bodies[url])
        }
        guard !offline else { throw URLError(.notConnectedToInternet) }
        let (data, headers) = body ?? (Data(), [:])
        guard let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil,
                                             headerFields: headers)
        else { throw URLError(.badServerResponse) }
        return (data, response)
    }
}

private final class TestClock: Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: 1_000_000))

    var now: Date { value.withLock { $0 } }

    func advance(_ seconds: TimeInterval) {
        value.withLock { $0 += seconds }
    }
}

/// A scratch folder per test; `cache` is where the disk cache goes (created by the cache itself).
private struct TemporaryFolder {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "artwork-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    var cache: URL { root.appending(path: "cache", directoryHint: .isDirectory) }

    func entries(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).sorted()
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// An image download that never ends: a 200 whose body is past the limit with no length given (`/streamed`), or
/// that declares 10 MB and sends 1 KB (`/declared`). Records when the loading system stops it.
private final class EndlessImageProtocol: URLProtocol, @unchecked Sendable {
    private static let stops = Mutex<[String: Int]>([:])

    static func stopped(_ path: String) -> Int {
        stops.withLock { $0[path] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let declared = url.path() == "/declared"
        var headers = ["Content-Type": "image/png"]
        if declared {
            headers["Content-Length"] = "10000000"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // URLSession hands over the response with the first bytes; the body never ends.
        for _ in 0..<(declared ? 1 : 4) {
            client?.urlProtocol(self, didLoad: Data(repeating: 0, count: declared ? 1024 : 64 * 1024))
        }
    }

    override func stopLoading() {
        let path = request.url?.path() ?? ""
        Self.stops.withLock { $0[path, default: 0] += 1 }
    }
}
