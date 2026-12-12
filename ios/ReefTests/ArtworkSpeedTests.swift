import Foundation
import Synchronization
import Testing
import UIKit
@testable import Reef

/// Artwork that shows fast and then stays: decoded covers never wait for the disk, visible covers go first and
/// abandoned ones are never asked for, a displayed cover is never swapped for Spotify's, Spotify matches and artist
/// photos outlast a relaunch within bounds, and the next rows are loaded ahead through the same caches.
@MainActor
struct ArtworkSpeedTests {
    private static let serverA = ServerAddress("http://a.test:5274")!
    private static let serverB = ServerAddress("http://b.test:5274")!
    private static let cover = URL(string: "https://img.test/cover.png")!
    private static let tide = ArtworkIdentity.track(Track(id: "fixAAAAAAA1", title: "Tide", artist: "Band"))!
    private static let band = ArtworkIdentity.artist("Band")!
    private static let bandID = "UCfixtureartist000000001"
    private static let topicID = "UCfixtureartist000000009"
    private static let spotifyImage = URL(string: "https://i.scdn.co/image/" + String(repeating: "ab", count: 20))!

    // MARK: Disk writes

    @Test func aDecodedCoverShowsWithoutWaitingForItsDiskWrite() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let clock = BlockingClock()
        let disk = try #require(Self.cache(folder, clock: clock))
        let server = ArtServer()
        server.serve(Self.cover, Self.png(.systemTeal, side: 400))
        let loader = ArtworkLoader(transport: server, server: Self.serverA, disk: disk)
        clock.blockNextCall()
        defer { clock.release() }

        let small = Task { await loader.image(for: Self.cover, pixels: 64) }
        #expect(await Self.eventually { loader.cached(Self.cover, pixels: 64) != nil })
        #expect(await Self.eventually { clock.isBlocked })
        // Another size while the bytes are still being written: from those bytes, not a second download.
        let large = Task { await loader.image(for: Self.cover, pixels: 384) }
        #expect(await Self.eventually { loader.cached(Self.cover, pixels: 384) != nil })
        #expect(server.count(Self.cover) == 1)

        clock.release()
        #expect(await small.value != nil)
        #expect(await large.value != nil)
        let name = ArtworkDiskCache.entryName(namespace: Self.serverA.baseURL.absoluteString, url: Self.cover)
        #expect(await Self.eventually { await disk.data(named: name) != nil })
    }

    @Test func aStoredCoverIsReadWhileAnotherIsBeingWritten() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let clock = BlockingClock()
        let disk = try #require(Self.cache(folder, clock: clock))
        let namespace = Self.serverA.baseURL.absoluteString
        await disk.store(Self.png(.systemTeal), named: ArtworkDiskCache.entryName(namespace: namespace, url: Self.cover))
        let server = ArtServer()
        let other = URL(string: "https://img.test/other.png")!
        server.serve(other, Self.png(.systemRed))
        let loader = ArtworkLoader(transport: server, server: Self.serverA, disk: disk)
        clock.blockNextCall()
        defer { clock.release() }
        let writing = Task { await loader.image(for: other, pixels: 64) }
        #expect(await Self.eventually { clock.isBlocked })

        let reading = Task { await loader.image(for: Self.cover, pixels: 64) }
        #expect(await Self.eventually { loader.cached(Self.cover, pixels: 64) != nil })
        #expect(server.count(Self.cover) == 0)
        clock.release()
        _ = await (writing.value, reading.value)
    }

    // MARK: Download order

    @Test func downloadsAreBoundedAndAnAbandonedQueuedCoverIsNeverAskedFor() async {
        let server = ArtServer()
        server.hold(host: "img.test")
        let urls = Self.urls(10)
        for url in urls { server.serve(url, Self.png(.systemTeal)) }
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let views = urls.map { url in Task { await loader.image(for: url, pixels: 64) } }
        #expect(await Self.eventually { server.total == 6 })
        await Self.settle()
        #expect(server.total == 6)

        views[8].cancel()
        views[9].cancel()
        await Self.settle()
        // Asked for again, a dropped cover gets its own download.
        let again = Task { await loader.image(for: urls[9], pixels: 64) }
        await Self.settle()
        server.releaseAll()
        for view in views.prefix(8) { #expect(await view.value != nil) }
        #expect(await again.value != nil)
        #expect(server.count(urls[8]) == 0)
        #expect(server.count(urls[9]) == 1)
    }

    @Test func visibleCoversGoAheadOfGuessesAndAGuessAViewWantsIsPromoted() async {
        let server = ArtServer()
        server.hold(host: "img.test")
        let urls = Self.urls(8)
        for url in urls { server.serve(url, Self.png(.systemTeal)) }
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let guesses = urls.prefix(6).map { url in
            Task { await loader.image(for: url, pixels: 64, priority: .speculative) }
        }
        #expect(await Self.eventually { server.total == 2 })
        await Self.settle()
        #expect(server.total == 2)

        // A view asks for a new cover and for one that was only a guess: both start now.
        let fresh = Task { await loader.image(for: urls[7], pixels: 64) }
        let promoted = Task { await loader.image(for: urls[5], pixels: 64) }
        #expect(await Self.eventually { server.total == 4 })
        #expect(server.count(urls[7]) == 1)
        #expect(server.count(urls[5]) == 1)
        await Self.settle()
        #expect(server.total == 4)
        server.releaseAll()
        for guess in guesses { #expect(await guess.value != nil) }
        _ = await (fresh.value, promoted.value)
        #expect(server.total == 7)
    }

    @Test func aServerChangeDropsTheOldServersQueuedCovers() async {
        let server = ArtServer()
        server.hold(host: "img.test")
        let urls = Self.urls(9)
        for url in urls { server.serve(url, Self.png(.systemTeal)) }
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let views = urls.map { url in Task { await loader.image(for: url, pixels: 64) } }
        #expect(await Self.eventually { server.total == 6 })
        await Self.settle()
        loader.serverDidChange(to: Self.serverB)
        server.releaseAll()
        for view in views { _ = await view.value }
        #expect(server.total == 6)
        #expect(urls.allSatisfy { loader.cached($0, pixels: 64) == nil })
    }

    // MARK: Sizes

    @Test func aViewThatFitsTheServersOwnCopyAsksForItAndALargerOneKeepsItsSize() async {
        let base = Self.serverA.baseURL
        let row = URL(string: "http://a.test:5274/api/art/aaaaaaaaaa1?size=160")!
        let own = URL(string: "http://a.test:5274/api/art/aaaaaaaaaa1?size=128")!
        #expect(ArtworkSource.effectiveURL(for: row, pixels: 128, server: base) == own)
        #expect(ArtworkSource.effectiveURL(for: row, pixels: 64, server: base) == own)
        // A 48 pt row at 3x needs 144 px: 128 would blur it.
        #expect(ArtworkSource.effectiveURL(for: row, pixels: 192, server: base) == row)
        #expect(ArtworkSource.effectiveURL(for: row, pixels: 128) == row)
        let untouched = [
            "http://b.test:5274/api/art/aaaaaaaaaa1?size=160", "http://a.test:5274/api/art/aaaaaaaaaa1?size=160&x=1",
            "http://a.test:5274/api/art/aaaaaaaaaa1", "http://a.test:5274/api/art/aaaaaaaaaa1?size=96",
            "http://a.test:5274/api/stream/aaaaaaaaaa1?size=160", "http://a.test:5274/api/art/a/b?size=160",
        ]
        for text in untouched {
            let url = URL(string: text)!
            #expect(ArtworkSource.effectiveURL(for: url, pixels: 128, server: base) == url, "\(text)")
        }

        // The larger copy a row already loaded serves the small view: no second download.
        let server = ArtServer()
        server.serve(row, Self.png(.systemTeal, side: 160))
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        #expect(await loader.image(for: row, pixels: 192) != nil)
        #expect(loader.cached(row, pixels: 120) != nil)
        #expect(server.total == 1)
    }

    @Test func theLargerCopyOnDiskServesASmallViewAfterARelaunch() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.url))
        let row = URL(string: "http://a.test:5274/api/art/aaaaaaaaaa1?size=160")!
        await disk.store(Self.png(.systemTeal, side: 160),
                         named: ArtworkDiskCache.entryName(namespace: Self.serverA.baseURL.absoluteString, url: row))
        let server = ArtServer()
        let loader = ArtworkLoader(transport: server, server: Self.serverA, disk: disk)
        #expect(await loader.image(for: row, pixels: 120) != nil)
        #expect(server.total == 0)
    }

    // MARK: Showing

    @Test func aSmallerCopyOfTheSameArtShowsAtOnceWhileTheLargeOneLoads() async throws {
        let server = ArtServer()
        let row = URL(string: "http://a.test:5274/api/art/aaaaaaaaaa1?size=160")!
        let header = URL(string: "http://a.test:5274/api/art/aaaaaaaaaa1?size=600")!
        server.serve(row, Self.png(.systemTeal, side: 160))
        server.serve(header, Self.png(.systemTeal, side: 600))
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        _ = await loader.image(for: row, pixels: 192)
        #expect(loader.cached(header, pixels: 1024) == nil)
        server.hold(host: "a.test")
        let slot = ArtworkSlot()
        let show = Task { await slot.show(header, using: loader, pixels: 1024) }
        #expect(await Self.eventually { slot.image != nil })
        #expect(slot.image?.cgImage?.width == 160)
        server.releaseAll()
        await show.value
        #expect(slot.image?.cgImage?.width == 600)
    }

    @Test func aKnownMatchHoldsTheCoverBackInsteadOfSwappingIt() async throws {
        let server = ArtServer()
        server.match(Self.tide)
        server.serve(Self.cover, Self.png(.systemTeal))
        server.serve(Self.spotifyImage, Self.png(.systemRed))
        let resolver = Self.resolver(server)
        _ = await resolver.lookup(Self.tide)
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        server.hold(host: "i.scdn.co")
        let slot = ArtworkSlot(grace: .seconds(30))
        let show = Task { await slot.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64) }
        #expect(await Self.eventually { server.count(Self.spotifyImage) == 1 && server.count(Self.cover) == 1 })
        await Self.settle()
        #expect(slot.image == nil)
        server.releaseAll()
        await show.value
        #expect(try Self.isRed(slot.image))
        #expect(slot.match != nil)
    }

    @Test func aKnownMatchHoldsTheCoverForLessThanAnEyeNotices() async throws {
        #expect(ArtworkRace.grace <= .milliseconds(75))
        let server = ArtServer()
        server.match(Self.tide)
        server.serve(Self.cover, Self.png(.systemTeal))
        server.serve(Self.spotifyImage, Self.png(.systemRed))
        let resolver = Self.resolver(server)
        _ = await resolver.lookup(Self.tide)
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        server.hold(host: "i.scdn.co")
        let slot = ArtworkSlot()
        let show = Task { await slot.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64) }
        #expect(await Self.eventually { slot.image != nil })
        #expect(try !Self.isRed(slot.image))
        server.releaseAll()
        await show.value
        #expect(try !Self.isRed(slot.image))
    }

    @Test func aCoverReadyBeforeAnUnknownMatchShowsAtOnceAndStays() async throws {
        let server = ArtServer()
        server.match(Self.tide)
        server.serve(Self.cover, Self.png(.systemTeal))
        server.serve(Self.spotifyImage, Self.png(.systemRed))
        server.hold(host: "a.test")
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let resolver = Self.resolver(server)
        // However long a known match could hold a cover, an unknown one never does.
        let slot = ArtworkSlot(grace: .seconds(30))
        let show = Task { await slot.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64) }
        #expect(await Self.eventually { slot.image != nil })
        #expect(slot.image != nil && slot.match == nil)
        server.releaseAll()
        await show.value
        // Spotify's art loaded for the next view, but what shows stays, also when the view comes back.
        #expect(try !Self.isRed(slot.image))
        await slot.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64)
        #expect(try !Self.isRed(slot.image))
        #expect(slot.match == nil)
        let next = ArtworkSlot()
        await next.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64)
        #expect(try Self.isRed(next.image))
        #expect(next.match != nil)
    }

    @Test func aCoverTakesSpotifyArtOnlyWhileItsViewIsOffScreen() async throws {
        let server = ArtServer()
        server.match(Self.tide)
        server.match(Self.band)
        server.serve(Self.cover, Self.png(.systemTeal))
        server.serve(Self.spotifyImage, Self.png(.systemRed))
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let resolver = Self.resolver(server)
        _ = await loader.image(for: Self.cover, pixels: 64)
        // A lazy list keeps a card's view (and its picture) while it is scrolled away.
        let card = ArtworkSlot()
        await card.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64)
        #expect(try !Self.isRed(card.image))
        card.wentOffScreen(using: loader, resolver: resolver, pixels: 64)
        #expect(try Self.isRed(card.image))
        #expect(card.match != nil)
        await card.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64)
        #expect(try Self.isRed(card.image))

        // An artist keeps the picture they have.
        let artist = ArtworkSlot()
        await artist.show(Self.cover, identity: Self.band, artist: ArtistReference(id: Self.bandID, art: .card),
                          using: loader, resolver: resolver, photos: ArtistPhotos(), pixels: 64)
        _ = await resolver.lookup(Self.band)
        artist.wentOffScreen(using: loader, resolver: resolver, pixels: 64)
        #expect(try !Self.isRed(artist.image))
        // Nor does anything change once Spotify is off.
        let off = ArtworkSlot()
        await off.show(Self.cover, using: loader, pixels: 64)
        resolver.sourcesDidChange(.off)
        off.wentOffScreen(using: loader, resolver: resolver, pixels: 64)
        #expect(try !Self.isRed(off.image))
    }

    @Test func aCoverAlreadyOnTheDeviceShowsAtOnceWhileAnUnknownMatchIsAskedFor() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.url))
        await disk.store(Self.png(.systemTeal), named: ArtworkDiskCache.entryName(
            namespace: Self.serverA.baseURL.absoluteString, url: Self.cover))
        let server = ArtServer()
        server.hold(host: "a.test")
        let loader = ArtworkLoader(transport: server, server: Self.serverA, disk: disk)
        let resolver = Self.resolver(server)
        let slot = ArtworkSlot(grace: .seconds(30))
        let show = Task {
            await slot.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64)
        }
        #expect(await Self.eventually { slot.image != nil })
        server.releaseAll()
        await show.value
    }

    @Test func theLockScreenCoverIsNotSwappedEither() async throws {
        let server = ArtServer()
        server.match(Self.tide)
        server.serve(Self.cover, Self.png(.systemTeal))
        server.serve(Self.spotifyImage, Self.png(.systemRed))
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let resolver = Self.resolver(server)
        // On the lock screen already: the cover in memory.
        _ = await loader.image(for: Self.cover, pixels: NowPlayingArtwork.pixels)
        let artwork = NowPlayingArtwork(loader: loader, resolver: resolver)
        var delivered = 0
        #expect(artwork.show(Self.cover, identity: Self.tide) { _ in delivered += 1 } != nil)
        #expect(await Self.eventually { loader.cached(Self.spotifyImage, pixels: NowPlayingArtwork.pixels) != nil })
        await Self.settle()
        #expect(delivered == 0)
        #expect(try !Self.isRed(artwork.image))
        // The song's next turn has Spotify's art from the start.
        #expect(artwork.show(nil) { _ in } == nil)
        #expect(try Self.isRed(artwork.show(Self.cover, identity: Self.tide) { _ in }))
        #expect(artwork.match != nil)
    }

    // MARK: Spotify lookups

    @Test func aVisibleLookupGoesAheadOfGuessesAndTakesAPlaceFromOneWhenFull() async {
        let server = ArtServer()
        server.hold(host: "a.test")
        var limits = SpotifyArtworkResolver.Limits()
        limits.maxPending = 3
        let resolver = Self.resolver(server, limits: limits)
        var guesses: [Task<SpotifyArtworkResolver.Lookup, Never>] = []
        for index in 0..<3 {
            guesses.append(Task {
                await resolver.lookup(ArtworkIdentity.artist("Guess \(index)")!, priority: .speculative)
            })
            await Self.settle()
        }
        // One guess at a time, so a view's lookup always finds a free request.
        #expect(server.lookups == ["Guess 0"])
        let visible = Task { await resolver.lookup(Self.band) }
        #expect(await Self.eventually { server.lookups.contains("Band") })
        #expect(server.lookups == ["Guess 0", "Band"])
        server.releaseAll()
        // The last guess gave up its place.
        #expect(await guesses[2].value == .unknown)
        #expect(await visible.value == .miss)
        #expect(await guesses[1].value == .miss)
        #expect(server.lookups == ["Guess 0", "Band", "Guess 1"])
    }

    @Test func matchesOutlastARelaunchOnTheirServerAndAreCheckedAgainWithoutBlocking() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.url))
        let server = ArtServer()
        server.match(Self.tide)
        let clock = MainClock()
        let first = Self.resolver(server, disk: disk, clock: clock)
        let found = await first.lookup(Self.tide)
        _ = await first.lookup(Self.band)  // a miss: never written
        await first.flush()

        // Private: hashed names only, nothing says which server or song.
        let files = folder.files
        #expect(files.count == 1)
        let text = String(decoding: try Data(contentsOf: #require(files.first)), as: UTF8.self)
        for word in ["Tide", "Band", "a.test", "5274"] {
            #expect(!text.contains(word), "\(word)")
        }

        clock.now += 60 * 60
        server.offline = true
        let current = ServerBox(Self.serverA)
        let relaunched = SpotifyArtworkResolver(api: { ReefAPI(server: current.server, transport: server) }, disk: disk,
                                                now: { clock.now })
        guard case .match(let match) = found else { Issue.record("a match"); return }
        let kept = try #require(relaunched.cached(Self.tide))
        #expect(kept.imageURL == match.imageURL)
        #expect(kept.spotifyURL == match.spotifyURL)
        #expect(kept.title == "Tide")
        // An old answer is asked about once in the background; being offline changes nothing.
        #expect(await Self.eventually { server.lookups.count == 3 })
        await Self.settle()
        #expect(relaunched.cached(Self.tide) != nil)

        current.server = Self.serverB
        relaunched.serverDidChange()
        #expect(relaunched.cached(Self.tide) == nil)
        current.server = Self.serverA
        relaunched.serverDidChange()
        #expect(relaunched.cached(Self.tide) != nil)

        // Past its lifetime it counts for nothing.
        clock.now += 8 * 24 * 60 * 60
        #expect(relaunched.cached(Self.tide) == nil)
        let late = Self.resolver(server, disk: disk, clock: clock)
        #expect(late.cached(Self.tide) == nil)
    }

    @Test func aBackgroundCheckThatFindsNoMatchForgetsTheKeptOne() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.url))
        let server = ArtServer()
        server.match(Self.tide)
        let clock = MainClock()
        let resolver = Self.resolver(server, disk: disk, clock: clock)
        _ = await resolver.lookup(Self.tide)
        clock.now += 60 * 60
        server.forgetMatches()
        #expect(resolver.cached(Self.tide) != nil)
        #expect(await Self.eventually { resolver.cached(Self.tide) == nil })
        await resolver.flush()
        #expect(Self.resolver(server, disk: disk, clock: clock).cached(Self.tide) == nil)
    }

    @Test func spotifyOffErasesTheServersKeptMatches() async throws {
        for reason in ["source list", "answer"] {
            let folder = ScratchFolder()
            defer { folder.remove() }
            let disk = try #require(ArtworkDiskCache(directory: folder.url))
            let server = ArtServer()
            server.match(Self.tide)
            let clock = MainClock()
            let resolver = Self.resolver(server, disk: disk, clock: clock)
            _ = await resolver.lookup(Self.tide)
            await resolver.flush()
            #expect(Self.resolver(server, disk: disk, clock: clock).cached(Self.tide) != nil)
            if reason == "answer" {
                // A kept match is asked about again once it is old: that is how the app hears Spotify is off.
                server.spotifyOff = true
                clock.now += 60 * 60
                let epoch = resolver.epoch
                #expect(resolver.cached(Self.tide) != nil)
                #expect(await Self.eventually { resolver.epoch == epoch + 1 })
            } else {
                resolver.sourcesDidChange(.off)
            }
            await resolver.flush()
            #expect(folder.files.isEmpty, "\(reason)")
            #expect(Self.resolver(server, disk: disk, clock: clock).cached(Self.tide) == nil, "\(reason)")
        }
    }

    @Test func aQuickReturnToAServerSeesItsLatestChoicesNotTheFileBeforeThem() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let clock = BlockingClock()
        let disk = try #require(Self.cache(folder, clock: clock))
        let server = ArtServer()
        server.match(Self.tide)
        server.match(Self.band)
        let current = ServerBox(Self.serverA)
        let resolver = SpotifyArtworkResolver(api: { ReefAPI(server: current.server, transport: server) }, disk: disk,
                                              now: { Date(timeIntervalSince1970: 1_000_000) })
        func visitTheOtherServer() {
            current.server = Self.serverB
            resolver.serverDidChange()
            current.server = Self.serverA
            resolver.serverDidChange()
        }
        _ = await resolver.lookup(Self.tide)
        await resolver.flush()
        // Learned just before leaving, the write still on its way.
        _ = await resolver.lookup(Self.band)
        clock.blockNextCall()
        defer { clock.release() }
        visitTheOtherServer()
        #expect(resolver.cached(Self.band) != nil)
        #expect(resolver.cached(Self.tide) != nil)

        // Spotify off just before leaving: the erased matches don't come back from the file.
        resolver.sourcesDidChange(.off)
        visitTheOtherServer()
        #expect(resolver.isAvailable)
        #expect(resolver.cached(Self.band) == nil)
        #expect(resolver.cached(Self.tide) == nil)
        clock.release()
        await resolver.flush()
        #expect(folder.files.isEmpty)
    }

    @Test func keptMatchesAreBoundedAndAnEditedFileIsNotTrusted() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.url))
        let server = ArtServer()
        let clock = MainClock()
        var limits = SpotifyArtworkResolver.Limits()
        limits.maxEntries = 3
        let names = (0..<5).map { ArtworkIdentity.artist("Artist \($0)")! }
        let resolver = Self.resolver(server, limits: limits, disk: disk, clock: clock)
        for name in names {
            server.match(name)
            _ = await resolver.lookup(name)
            clock.now += 1
        }
        await resolver.flush()
        let reopened = Self.resolver(server, limits: limits, disk: disk, clock: clock)
        #expect(names.map { reopened.cached($0) != nil } == [false, false, true, true, true])

        let file = try #require(folder.files.first)
        let good = try String(contentsOf: file, encoding: .utf8)
        let hash = String(repeating: "ab", count: 20)
        for bad in [good.replacing(hash, with: String(repeating: "zz", count: 20)), "{}", "not json",
                    String(good.dropLast(10)), good.replacing("\"artist\"", with: "\"playlist\"")] {
            try #require(bad != good)
            try Data(bad.utf8).write(to: file)
            let edited = Self.resolver(server, limits: limits, disk: disk, clock: clock)
            #expect(names.allSatisfy { edited.cached($0) == nil })
        }
        // Written by a clock far ahead: not kept past its time.
        try Data(good.utf8).write(to: file)
        clock.now -= 30 * 24 * 60 * 60
        let early = Self.resolver(server, limits: limits, disk: disk, clock: clock)
        #expect(names.allSatisfy { early.cached($0) == nil })
    }

    // MARK: Artist photos

    @Test func anArtistPagesOwnPhotoIsKeptEverywhereAndAcrossVisits() async throws {
        let folder = ScratchFolder()
        defer { folder.remove() }
        let disk = try #require(ArtworkDiskCache(directory: folder.url))
        let server = ArtServer()
        server.match(Self.band)
        server.serve(Self.spotifyImage, Self.png(.systemRed))
        let (page, card, later) = (Self.urls(3)[0], Self.urls(3)[1], Self.urls(3)[2])
        for (url, side) in [(page, 20), (card, 30), (later, 40)] {
            server.serve(url, Self.png(.systemTeal, side: side))
        }
        let songCover = Self.cover
        server.serve(songCover, Self.png(.systemTeal, side: 50))
        let photos = ArtistPhotos(server: Self.serverA, disk: disk)
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let resolver = Self.resolver(server)
        func width(_ url: URL?, _ art: ArtistReference.Art, id: String = Self.bandID,
                   photos: ArtistPhotos, aliases: [String] = []) async -> Int? {
            let slot = ArtworkSlot()
            await slot.show(url, identity: Self.band, artist: ArtistReference(id: id, aliases: aliases, art: art),
                            using: loader, resolver: resolver, photos: photos, pixels: 64)
            return slot.match == nil ? slot.image?.cgImage?.width : -1
        }
        // A card's photo first; the page's own replaces it and stays, whatever is offered later.
        #expect(await width(card, .card, photos: photos) == 30)
        #expect(await width(page, .page, photos: photos, aliases: [Self.topicID]) == 20)
        #expect(await width(card, .card, photos: photos) == 20)
        #expect(await width(later, .page, photos: photos) == 20)
        // A library tile only has a song's cover: the same photo, also under the artist's other id.
        #expect(await width(songCover, .none, photos: photos) == 20)
        #expect(await width(songCover, .none, id: Self.topicID, photos: photos) == 20)
        // A photo by id never needed a lookup by name.
        #expect(server.lookups.isEmpty)

        await photos.flush()
        let relaunched = ArtistPhotos(server: Self.serverA, disk: disk)
        #expect(await width(later, .page, photos: relaunched) == 20)
        relaunched.serverDidChange(to: Self.serverB)
        #expect(await width(later, .page, photos: relaunched) == 40)
        // No photo known by id: Spotify's portrait by name, as before.
        let unknown = ArtistPhotos(server: Self.serverA)
        #expect(await width(nil, .none, photos: unknown) == -1)
    }

    @Test func aKeptPhotoThatIsGoneGivesWayToTheOneOffered() async throws {
        let server = ArtServer()
        let (old, new) = (Self.urls(2)[0], Self.urls(2)[1])
        server.serve(old, Self.png(.systemTeal, side: 20))
        server.serve(new, Self.png(.systemTeal, side: 30))
        let photos = ArtistPhotos(server: Self.serverA)
        let page = ArtistReference(id: Self.bandID, art: .page)
        let first = ArtworkSlot()
        await first.show(old, artist: page, using: ArtworkLoader(transport: server), photos: photos, pixels: 64)
        server.remove(old)
        let loader = ArtworkLoader(transport: server)
        for _ in 0..<2 {
            let slot = ArtworkSlot()
            await slot.show(new, artist: page, using: loader, photos: photos, pixels: 64)
            #expect(slot.image?.cgImage?.width == 30)
        }
        // The replacement is the choice now: the dead one was asked for once (plus its first load).
        #expect(server.count(old) == 2)
    }

    @Test func aKeptPhotoThatFailsForAMomentStaysTheChoice() async throws {
        let server = ArtServer()
        let (kept, offered) = (Self.urls(2)[0], Self.urls(2)[1])
        server.serve(kept, Self.png(.systemTeal, side: 20))
        server.serve(offered, Self.png(.systemTeal, side: 30))
        let photos = ArtistPhotos(server: Self.serverA)
        let page = ArtistReference(id: Self.bandID, art: .page)
        func width(_ url: URL) async -> Int? {
            let slot = ArtworkSlot()
            await slot.show(url, artist: page, using: ArtworkLoader(transport: server), photos: photos, pixels: 64)
            return slot.image?.cgImage?.width
        }
        #expect(await width(kept) == 20)
        server.breakDown(kept)
        #expect(await width(offered) == 30)
        server.serve(kept, Self.png(.systemTeal, side: 20))
        #expect(await width(offered) == 20)
    }

    @Test func aShownArtistKeepsItsPictureWhenAPhotoIsLearnedMeanwhile() async throws {
        let server = ArtServer()
        let photo = Self.urls(1)[0]
        server.serve(Self.cover, Self.png(.systemTeal, side: 50))
        server.serve(photo, Self.png(.systemTeal, side: 20))
        let photos = ArtistPhotos(server: Self.serverA)
        let loader = ArtworkLoader(transport: server)
        let tile = ArtworkSlot()
        let reference = ArtistReference(id: Self.bandID, art: .none)
        await tile.show(Self.cover, identity: Self.band, artist: reference, using: loader, photos: photos, pixels: 64)
        #expect(tile.image?.cgImage?.width == 50)
        let page = ArtworkSlot()
        await page.show(photo, artist: ArtistReference(id: Self.bandID, art: .page), using: loader, photos: photos,
                        pixels: 64)
        await tile.show(Self.cover, identity: Self.band, artist: reference, using: loader, photos: photos, pixels: 64)
        #expect(tile.image?.cgImage?.width == 50)
        let next = ArtworkSlot()
        await next.show(Self.cover, identity: Self.band, artist: reference, using: loader, photos: photos, pixels: 64)
        #expect(next.image?.cgImage?.width == 20)
    }

    @Test func anotherArtistOfTheSameNameNeverInheritsTheSpotifyPortraitShowing() async throws {
        let server = ArtServer()
        server.match(Self.band)
        server.serve(Self.spotifyImage, Self.png(.systemRed))
        let photo = Self.urls(1)[0]
        server.serve(photo, Self.png(.systemTeal, side: 20))
        let photos = ArtistPhotos(server: Self.serverA)
        let loader = ArtworkLoader(transport: server)
        let resolver = Self.resolver(server)
        // One view reused for two artists called the same: the second has its own photo.
        let slot = ArtworkSlot()
        await slot.show(nil, identity: Self.band, artist: ArtistReference(id: Self.bandID, art: .none), using: loader,
                        resolver: resolver, photos: photos, pixels: 64)
        #expect(try Self.isRed(slot.image))
        await slot.show(photo, identity: Self.band, artist: ArtistReference(id: Self.topicID, art: .card), using: loader,
                        resolver: resolver, photos: photos, pixels: 64)
        #expect(slot.image?.cgImage?.width == 20)
        #expect(slot.match == nil)
    }

    // MARK: Loading ahead

    @Test func theNextRowsShowTheirFinalArtAtOnce() async throws {
        let server = ArtServer()
        server.match(Self.tide)
        server.serve(Self.spotifyImage, Self.png(.systemRed))
        let plain = Self.urls(1)[0]
        server.serve(Self.cover, Self.png(.systemTeal))
        server.serve(plain, Self.png(.systemTeal))
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let resolver = Self.resolver(server)
        let unmatched = ArtworkIdentity.artist("Nobody")!
        await ArtworkPreload.run([ArtworkPreload(url: Self.cover, identity: Self.tide),
                                  ArtworkPreload(url: plain, identity: unmatched)],
                                 pixels: 64, loader: loader, resolver: resolver, photos: nil)
        #expect(loader.cached(Self.spotifyImage, pixels: 64) != nil)
        #expect(loader.cached(plain, pixels: 64) != nil)
        // The cover Spotify's art stands for is not downloaded too.
        #expect(server.count(Self.cover) == 0)
        let (requests, lookups) = (server.total, server.lookups.count)
        let row = ArtworkSlot()
        await row.show(Self.cover, identity: Self.tide, using: loader, resolver: resolver, pixels: 64)
        #expect(try Self.isRed(row.image))
        #expect(row.match != nil)
        #expect(server.total == requests)
        #expect(server.lookups.count == lookups)
    }

    @Test func loadingAheadStopsWhenItsRowLeaves() async {
        let server = ArtServer()
        server.hold(host: "img.test")
        let urls = Self.urls(5)
        for url in urls { server.serve(url, Self.png(.systemTeal)) }
        let loader = ArtworkLoader(transport: server, server: Self.serverA)
        let ahead = Task {
            await ArtworkPreload.run(urls.map { ArtworkPreload(url: $0) }, pixels: 64, loader: loader, resolver: nil,
                                     photos: nil)
        }
        #expect(await Self.eventually { server.total == 1 })
        ahead.cancel()
        server.releaseAll()
        await ahead.value
        #expect(server.total == 1)
    }

    // MARK: Helpers

    private static func cache(_ folder: ScratchFolder, clock: BlockingClock) -> ArtworkDiskCache? {
        ArtworkDiskCache(directory: folder.url, now: { clock.now() })
    }

    private static func resolver(_ server: ArtServer, limits: SpotifyArtworkResolver.Limits = .init(),
                                 disk: ArtworkDiskCache? = nil, clock: MainClock = MainClock()) -> SpotifyArtworkResolver {
        SpotifyArtworkResolver(api: { ReefAPI(server: serverA, transport: server) }, limits: limits, disk: disk,
                               now: { clock.now })
    }

    private static func urls(_ count: Int) -> [URL] {
        (0..<count).map { URL(string: "https://img.test/\($0).png")! }
    }

    private static func png(_ color: UIColor, side: Int = 32) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// Red (the Spotify image) or not (the server's cover).
    private static func isRed(_ image: UIImage?) throws -> Bool {
        let cgImage = try #require(image?.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        try #require(drawn)
        return pixel[0] > 180 && pixel[1] < 100
    }

    /// Lets anything that was going to happen happen.
    private static func settle() async {
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(30))
    }

    private static func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }
}

@MainActor
private final class MainClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
}

@MainActor
private final class ServerBox {
    var server: ServerAddress

    init(_ server: ServerAddress) {
        self.server = server
    }
}

/// A disk cache clock whose next call off the main thread can be made to block (a slow write) until released.
private final class BlockingClock: Sendable {
    private struct State {
        var armed = false
        var blocked = false
    }

    private let state = Mutex(State())
    private let gate = DispatchSemaphore(value: 0)

    var isBlocked: Bool { state.withLock { $0.blocked } }

    func blockNextCall() {
        state.withLock { $0.armed = true }
    }

    func release() {
        let waiting = state.withLock { state in
            let blocked = state.blocked
            state = State()
            return blocked
        }
        if waiting { gate.signal() }
    }

    func now() -> Date {
        let blocks = state.withLock { state in
            guard state.armed, !Thread.isMainThread else { return false }
            state.armed = false
            state.blocked = true
            return true
        }
        if blocks { gate.wait() }
        return Date(timeIntervalSince1970: 1_000_000)
    }
}

private struct ScratchFolder {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "artwork-speed-\(UUID().uuidString)", directoryHint: .isDirectory)
    var url: URL { root.appending(path: "cache", directoryHint: .isDirectory) }
    var files: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// A Reef server and its image hosts: images by URL, Spotify lookups by name, both countable and holdable per host.
private final class ArtServer: HTTPTransport {
    private struct State {
        var images: [URL: Data] = [:]
        var broken: Set<URL> = []
        var matches: Set<String> = []
        var requests: [URL] = []
        var lookups: [String] = []
        var held: Set<String> = []
        var waiting: [CheckedContinuation<Void, Never>] = []
        var offline = false
        var off = false
    }

    private let state = Mutex(State())

    var offline: Bool {
        get { state.withLock { $0.offline } }
        set { state.withLock { $0.offline = newValue } }
    }
    var spotifyOff: Bool {
        get { state.withLock { $0.off } }
        set { state.withLock { $0.off = newValue } }
    }
    /// Image requests.
    var total: Int { state.withLock { $0.requests.count } }
    /// Names looked up, in the order they were asked.
    var lookups: [String] { state.withLock { $0.lookups } }

    func count(_ url: URL) -> Int {
        state.withLock { state in state.requests.filter { $0 == url }.count }
    }

    func serve(_ url: URL, _ data: Data) {
        state.withLock { state in
            state.images[url] = data
            state.broken.remove(url)
        }
    }

    /// `url` answers 503 until it is served again.
    func breakDown(_ url: URL) {
        state.withLock { _ = $0.broken.insert(url) }
    }

    func remove(_ url: URL) {
        state.withLock { $0.images[url] = nil }
    }

    func match(_ identity: ArtworkIdentity) {
        state.withLock { _ = $0.matches.insert(identity.title) }
    }

    func forgetMatches() {
        state.withLock { $0.matches = [] }
    }

    func hold(host: String) {
        state.withLock { _ = $0.held.insert(host) }
    }

    func releaseAll() {
        let waiting = state.withLock { state in
            let waiting = state.waiting
            state.waiting = []
            state.held = []
            return waiting
        }
        for continuation in waiting { continuation.resume() }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let query = Dictionary(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .map { ($0.name, $0.value ?? "") } ?? [], uniquingKeysWith: { _, last in last })
        let isLookup = url.path() == "/api/artwork/spotify"
        state.withLock { state in
            if isLookup {
                state.lookups.append(query["title"] ?? "")
            } else {
                state.requests.append(url)
            }
        }
        await withCheckedContinuation { continuation in
            let goes = state.withLock { state in
                guard state.held.contains(url.host() ?? "") else { return true }
                state.waiting.append(continuation)
                return false
            }
            if goes { continuation.resume() }
        }
        let (offline, off, image, matched, broken) = state.withLock {
            ($0.offline, $0.off, $0.images[url], $0.matches.contains(query["title"] ?? ""), $0.broken.contains(url))
        }
        guard !offline else { throw URLError(.notConnectedToInternet) }
        func answer(_ status: Int, _ data: Data) -> (Data, HTTPURLResponse) {
            (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        guard !broken else { return answer(503, Data()) }
        guard isLookup else { return answer(image == nil ? 404 : 200, image ?? Data()) }
        if off { return answer(503, Data(#"{"error":"spotify_off"}"#.utf8)) }
        guard matched, let kind = query["kind"], let title = query["title"] else {
            return answer(404, Data(#"{"error":"no_match"}"#.utf8))
        }
        let id = "4PTG3Z6ehGkBFwjybzWkR8"
        let body = ["provider": "spotify", "kind": kind, "id": id, "title": title, "artist": query["artist"] ?? title,
                    "image_url": "https://i.scdn.co/image/" + String(repeating: "ab", count: 20),
                    "spotify_url": "https://open.spotify.com/\(kind)/\(id)"]
        return answer(200, try JSONSerialization.data(withJSONObject: body))
    }
}
