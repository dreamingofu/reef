import Foundation
import Synchronization
import Testing
import UIKit
@testable import Reef

/// Spotify artwork: the request and its strict answer, which identities may ask at all, the app-lifetime resolver
/// (shared, bounded, epoch-guarded, honest about 503 reasons) and the views that show a match only once its image
/// loaded, keeping the server's cover otherwise.
@MainActor
struct SpotifyArtworkTests {
    private static let serverA = ServerAddress("http://a.test:5274")!
    private static let serverB = ServerAddress("http://b.test:5274")!
    private static let cover = URL(string: "https://img.test/cover.png")!
    private static let tide = Track(id: "fixAAAAAAA1", title: "Tide", artist: "Band", album: "Deep", duration: 181.4)
    private static let tideIdentity = ArtworkIdentity.track(tide)!
    private static let hash = String(repeating: "ab", count: 20)

    // MARK: Request and answer

    @Test func theRequestCarriesOnlyTheIdentityAndASpotifyIDOnlyForSpotifyTracks() async throws {
        let transport = ScriptedTransport()
        transport.reply(path: "/api/artwork/spotify", status: 404, body: #"{"error":"no_match"}"#)
        let api = ReefAPI(server: Self.serverA, transport: transport)

        let spotify = Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: " Song  Name ", artist: "Band", duration: 200.6)
        #expect(try await api.spotifyArtwork(for: #require(ArtworkIdentity.track(spotify))) == .noMatch)
        #expect(try await api.spotifyArtwork(for: Self.tideIdentity) == .noMatch)
        #expect(try await api.spotifyArtwork(for: #require(ArtworkIdentity.artist("Band"))) == .noMatch)
        #expect(try await api.spotifyArtwork(for: #require(ArtworkIdentity.album(title: "Deep", artist: "Band"))) == .noMatch)

        let queries = transport.requests.map(Self.query)
        #expect(queries[0] == ["kind": "track", "title": "Song Name", "artist": "Band", "duration": "201",
                               "id": "4PTG3Z6ehGkBFwjybzWkR8"])
        #expect(queries[1] == ["kind": "track", "title": "Tide", "artist": "Band", "album": "Deep", "duration": "181"])
        #expect(queries[2] == ["kind": "artist", "title": "Band"])
        #expect(queries[3] == ["kind": "album", "title": "Deep", "artist": "Band"])
        #expect(transport.requests.allSatisfy { $0.httpMethod == "GET" && $0.url?.path() == "/api/artwork/spotify" })
    }

    @Test func onlyAStrictMatchOfTheAskedKindAndIDIsAccepted() async throws {
        let id = "4PTG3Z6ehGkBFwjybzWkR8"
        let spotifyTrack = try #require(ArtworkIdentity.track(Track(id: "sp:" + id, title: "Song", artist: "Band")))
        func body(_ changes: [String: Any]) -> String {
            var object: [String: Any] = ["provider": "spotify", "kind": "track", "id": id, "title": "Song",
                                         "artist": "Band", "image_url": "https://i.scdn.co/image/\(Self.hash)",
                                         "spotify_url": "https://open.spotify.com/track/\(id)"]
            for (key, value) in changes { object[key] = value }
            return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        let transport = ScriptedTransport()
        let api = ReefAPI(server: Self.serverA, transport: transport)

        transport.reply(path: "/api/artwork/spotify", status: 200, body: body([:]))
        guard case .match(let match) = try await api.spotifyArtwork(for: spotifyTrack) else {
            Issue.record("A valid answer is a match")
            return
        }
        #expect(match.imageURL.absoluteString == "https://i.scdn.co/image/\(Self.hash)")
        #expect(match.spotifyURL.absoluteString == "https://open.spotify.com/track/\(id)")

        let refused: [[String: Any]] = [
            ["provider": "deezer"],
            ["kind": "album", "spotify_url": "https://open.spotify.com/album/\(id)"],  // not the asked kind
            ["id": "1FixtureTideSpotify001", "spotify_url": "https://open.spotify.com/track/1FixtureTideSpotify001"],
            ["id": "UCfixtureartist000000001"],
            ["image_url": "https://i.scdn.co/image/\(Self.hash)?size=640"],
            ["image_url": "http://i.scdn.co/image/\(Self.hash)"],
            ["image_url": "https://i.scdn.co:8443/image/\(Self.hash)"],
            ["image_url": "https://i.scdn.co/image/\(Self.hash.uppercased())"],
            ["image_url": "https://user@i.scdn.co/image/\(Self.hash)"],
            ["image_url": "https://img.test/image/\(Self.hash)"],
            ["image_url": "https://i.scdn.co/image/\(Self.hash)#x"],
            ["spotify_url": "https://open.spotify.com/album/\(id)"],
            ["spotify_url": "https://open.spotify.com/track/\(id)?si=1"],
            ["title": 3],
        ]
        for change in refused {
            transport.reply(path: "/api/artwork/spotify", status: 200, body: body(change))
            #expect(try await api.spotifyArtwork(for: spotifyTrack) == .noMatch, "\(change)")
        }
    }

    @Test func eachStatusAndReasonHasItsOwnAnswer() async throws {
        let transport = ScriptedTransport()
        let api = ReefAPI(server: Self.serverA, transport: transport)
        let cases: [(Int, String, [String: String], SpotifyArtworkAnswer)] = [
            (404, #"{"error":"no_match","message":"x"}"#, [:], .noMatch),
            (404, "<!doctype html><title>404 Not Found</title>", [:], .unsupported),
            (400, #"{"error":"invalid_request"}"#, [:], .noMatch),
            (503, #"{"error":"spotify_off"}"#, [:], .off),
            (503, #"{"error":"busy"}"#, ["Retry-After": "7"], .busy(retryAfter: 7)),
            (503, #"{"error":"busy"}"#, [:], .busy(retryAfter: 5)),
            (503, #"{"error":"spotify_unavailable"}"#, [:], .unavailable),
            (503, "", [:], .unavailable),
            (500, "", [:], .unavailable),
        ]
        for (status, body, headers, expected) in cases {
            transport.reply(path: "/api/artwork/spotify", status: status, body: body, headers: headers)
            #expect(try await api.spotifyArtwork(for: Self.tideIdentity) == expected, "\(status) \(body)")
        }
        transport.offline = true
        await #expect(throws: URLError.self) { _ = try await api.spotifyArtwork(for: Self.tideIdentity) }
    }

    // MARK: Identity

    @Test func identitiesComeOnlyFromFieldsThatMeanWhatTheySay() throws {
        #expect(ArtworkIdentity.track(Track(id: "fixAAAAAAA1", title: "Tide", artist: ""))  == nil)
        #expect(ArtworkIdentity.track(Track(id: "fixAAAAAAA1", title: "  ", artist: "Band")) == nil)
        #expect(Self.tideIdentity.spotifyID == nil)
        #expect(Self.tideIdentity.duration == 181)
        #expect(ArtworkIdentity.track(Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "S", artist: "B"))?.spotifyID
                == "4PTG3Z6ehGkBFwjybzWkR8")
        #expect(ArtworkIdentity.track(Track(id: "mc:42", title: "S", artist: "B"))?.spotifyID == nil)
        #expect(ArtworkIdentity.album(title: "Deep", artist: nil) == nil)
        #expect(ArtworkIdentity.artist("Band")?.artist == nil)

        // Search cards name their artists; their subtitle (type · artists · year) is never read as one.
        let search = try Self.card(#"{"type":"album","id":"MPREfixturealbum01","title":"Deep","subtitle":"Album · Band · 2024","artists":[{"name":"Band","id":null},{"name":"Guest"}]}"#)
        #expect(ArtworkIdentity.card(search)?.artist == "Band, Guest")
        let uncredited = try Self.card(#"{"type":"album","id":"MPREfixturealbum01","title":"Deep","subtitle":"Album · 2024","artists":[]}"#)
        #expect(ArtworkIdentity.card(uncredited) == nil)
        // Home cards: artist names, or a bare year that is never an artist.
        let home = try Self.card(#"{"type":"album","id":"MPREfixturealbum01","title":"Deep","subtitle":"Band"}"#)
        #expect(ArtworkIdentity.card(home) == ArtworkIdentity.album(title: "Deep", artist: "Band"))
        let year = try Self.card(#"{"type":"album","id":"MPREfixturealbum01","title":"Deep","subtitle":"2024"}"#)
        #expect(ArtworkIdentity.card(year) == nil)
        // An artist page's release says type and year only: the page's artist is passed in.
        let release = BrowseCard(kind: .album, id: "MPREfixturealbum01", title: "Deep", subtitle: "Single · 2024")
        #expect(ArtworkIdentity.card(release) == nil)
        #expect(ArtworkIdentity.card(release, artist: "Band") == ArtworkIdentity.album(title: "Deep", artist: "Band"))
        let artist = try Self.card(#"{"type":"artist","id":"UCfixtureartist000000001","title":"Band","subtitle":"Artist · 1M"}"#)
        #expect(ArtworkIdentity.card(artist) == ArtworkIdentity.artist("Band"))
        let playlist = try Self.card(#"{"type":"playlist","id":"PLfixtureplaylist01","title":"Waves","subtitle":"Band"}"#)
        #expect(ArtworkIdentity.card(playlist) == nil)
    }

    @Test func aNameTooLongForTheServerIsNoIdentityNeverAShorterOne() {
        let exact = String(repeating: "a", count: 200)
        let over = String(repeating: "a", count: 201)
        #expect(ArtworkIdentity.artist(exact)?.title == exact)
        #expect(ArtworkIdentity.artist(over) == nil)
        #expect(ArtworkIdentity.album(title: "Deep", artist: over) == nil)
        #expect(ArtworkIdentity.track(Track(id: "fixAAAAAAA1", title: over, artist: "Band")) == nil)
        #expect(ArtworkIdentity.track(Track(id: "fixAAAAAAA1", title: "Tide", artist: "Band", album: over)) == nil)
        // Counted in code points like the server's Python: 101 accented letters written as e + combining accent are
        // 202 code points; 200 emoji are 200.
        #expect(ArtworkIdentity.artist(String(repeating: "e\u{301}", count: 101)) == nil)
        #expect(ArtworkIdentity.artist(String(repeating: "\u{1F3B5}", count: 200)) != nil)
        // Spaces collapse first, as on the server.
        #expect(ArtworkIdentity.artist("  " + exact + "   ")?.title == exact)
        #expect(ArtworkIdentity.track(Track(id: "fixAAAAAAA1", title: "Tide", artist: "Band", duration: 90_000)) == nil)
    }

    // MARK: Resolver

    @Test func lookupsOfOneIdentityShareOneRequestAndTheAnswerIsKept() async {
        let transport = ScriptedTransport(holding: true)
        let resolver = Self.resolver(transport)
        let waiters = (0..<3).map { _ in Task { await resolver.lookup(Self.tideIdentity) } }
        #expect(await transport.waitForPending(1))
        for _ in 0..<50 { await Task.yield() }
        #expect(transport.requests.count == 1)
        #expect(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
        for waiter in waiters {
            #expect(await waiter.value == .match(Self.match(Self.tideIdentity)))
        }
        #expect(resolver.cached(Self.tideIdentity) == Self.match(Self.tideIdentity))
        #expect(await resolver.lookup(Self.tideIdentity) == .match(Self.match(Self.tideIdentity)))
        #expect(transport.requests.count == 1)
    }

    @Test func aMissIsKeptForAWhileThenAskedAgain() async {
        let transport = ScriptedTransport()
        transport.reply(path: "/api/artwork/spotify", status: 404, body: #"{"error":"no_match"}"#)
        let clock = TestClock()
        let resolver = Self.resolver(transport, clock: clock)
        #expect(await resolver.lookup(Self.tideIdentity) == .miss)
        #expect(await resolver.lookup(Self.tideIdentity) == .miss)
        #expect(transport.requests.count == 1)
        clock.now += 11 * 60
        #expect(await resolver.lookup(Self.tideIdentity) == .miss)
        #expect(transport.requests.count == 2)
    }

    @Test func atMostTwoRequestsRunAndTooManyWaitingIdentitiesKeepTheirCovers() async {
        let transport = ScriptedTransport(holding: true)
        var limits = SpotifyArtworkResolver.Limits()
        limits.maxPending = 4
        let resolver = Self.resolver(transport, limits: limits)
        let identities = (0..<5).map { ArtworkIdentity.artist("Artist \($0)")! }
        let waiters = identities.prefix(4).map { identity in Task { await resolver.lookup(identity) } }
        #expect(await transport.waitForPending(2))
        for _ in 0..<50 { await Task.yield() }
        #expect(transport.requests.count == 2)
        // A fifth identity while four wait or run: not queued.
        #expect(await resolver.lookup(identities[4]) == .unknown)
        #expect(transport.requests.count == 2)

        #expect(transport.answer(status: 404, body: #"{"error":"no_match"}"#))
        #expect(await transport.waitForPending(2))
        #expect(transport.requests.count == 3)
        #expect(transport.answer(status: 404, body: #"{"error":"no_match"}"#))
        #expect(transport.answer(status: 404, body: #"{"error":"no_match"}"#))
        #expect(await transport.waitForPending(1))
        #expect(transport.answer(status: 404, body: #"{"error":"no_match"}"#))
        for waiter in waiters {
            #expect(await waiter.value == .miss)
        }
        #expect(transport.requests.count == 4)
    }

    @Test func busyPausesNewLookupsButKeepsAnswersAlreadyOnTheirWay() async {
        let transport = ScriptedTransport(holding: true)
        let clock = TestClock()
        let resolver = Self.resolver(transport, clock: clock)
        let band = ArtworkIdentity.artist("Band")!
        let queued = ArtworkIdentity.artist("Queued")!
        let first = Task { await resolver.lookup(Self.tideIdentity) }
        #expect(await transport.waitForPending(1))
        let second = Task { await resolver.lookup(band) }
        #expect(await transport.waitForPending(2))
        let third = Task { await resolver.lookup(queued) }
        for _ in 0..<50 { await Task.yield() }
        let epoch = resolver.epoch

        #expect(transport.answer(status: 503, body: #"{"error":"busy"}"#, headers: ["Retry-After": "5"]))
        #expect(await first.value == .unknown)
        // The queued lookup isn't sent while paused.
        #expect(await third.value == .unknown)
        #expect(transport.answer(status: 200, body: Self.matchBody(band)))
        #expect(await second.value == .match(Self.match(band)))
        #expect(resolver.cached(band) == Self.match(band))
        #expect(resolver.epoch == epoch)
        #expect(resolver.isAvailable)
        #expect(await resolver.lookup(queued) == .unknown)
        #expect(transport.requests.count == 2)

        clock.now += 6
        let retried = Task { await resolver.lookup(queued) }
        #expect(await transport.waitForPending(1))
        #expect(transport.answer(status: 404, body: #"{"error":"no_match"}"#))
        #expect(await retried.value == .miss)
    }

    @Test func spotifyOffForgetsEverythingOnceAndStopsAsking() async {
        let transport = ScriptedTransport()
        let resolver = Self.resolver(transport)
        transport.reply(path: "/api/artwork/spotify", status: 200, body: Self.matchBody(Self.tideIdentity))
        #expect(await resolver.lookup(Self.tideIdentity) == .match(Self.match(Self.tideIdentity)))
        let epoch = resolver.epoch

        transport.reply(path: "/api/artwork/spotify", status: 503, body: #"{"error":"spotify_off"}"#)
        #expect(await resolver.lookup(ArtworkIdentity.artist("Band")!) == .unknown)
        #expect(resolver.epoch == epoch + 1)
        #expect(!resolver.isAvailable)
        #expect(resolver.cached(Self.tideIdentity) == nil)
        // Views reloading for the new epoch ask nothing (no loop).
        for _ in 0..<3 {
            #expect(await resolver.lookup(Self.tideIdentity) == .unknown)
        }
        #expect(transport.requests.count == 2)
        #expect(resolver.epoch == epoch + 1)

        // The source list allowing Spotify again starts over.
        resolver.sourcesDidChange(.allowed)
        #expect(resolver.isAvailable)
        #expect(resolver.epoch == epoch + 2)
    }

    @Test func aServerWithoutTheRouteIsLeftAloneForAWhile() async {
        let transport = ScriptedTransport()
        transport.reply(path: "/api/artwork/spotify", status: 404, body: "<html>Not Found</html>")
        let clock = TestClock()
        let resolver = Self.resolver(transport, clock: clock)
        #expect(await resolver.lookup(Self.tideIdentity) == .unknown)
        for index in 0..<20 {
            #expect(await resolver.lookup(ArtworkIdentity.artist("Artist \(index)")!) == .unknown)
        }
        #expect(transport.requests.count == 1)
        #expect(resolver.isAvailable)
        clock.now += 11 * 60
        _ = await resolver.lookup(Self.tideIdentity)
        #expect(transport.requests.count == 2)
    }

    @Test func anAnswerFromBeforeAServerChangeNeverCountsAfterIt() async {
        let transport = ScriptedTransport(holding: true)
        let current = ServerBox(Self.serverA)
        let resolver = SpotifyArtworkResolver(api: { ReefAPI(server: current.server, transport: transport) })
        let old = Task { await resolver.lookup(Self.tideIdentity) }
        #expect(await transport.waitForPending(1))
        current.server = Self.serverB
        resolver.serverDidChange()
        current.server = Self.serverA
        resolver.serverDidChange()
        #expect(await old.value == .unknown)

        let fresh = Task { await resolver.lookup(Self.tideIdentity) }
        #expect(await transport.waitForPending(2))
        // The old request answers first: it fills nothing.
        #expect(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
        for _ in 0..<50 { await Task.yield() }
        #expect(resolver.cached(Self.tideIdentity) == nil)
        #expect(transport.answer(status: 404, body: #"{"error":"no_match"}"#))
        #expect(await fresh.value == .miss)
        #expect(resolver.cached(Self.tideIdentity) == nil)
    }

    @Test func aCancelledWaiterLeavesTheSharedLookupToTheOthers() async {
        let transport = ScriptedTransport(holding: true)
        var limits = SpotifyArtworkResolver.Limits()
        limits.maxConcurrent = 1
        let resolver = Self.resolver(transport, limits: limits)
        let band = ArtworkIdentity.artist("Band")!

        let leaving = Task { await resolver.lookup(Self.tideIdentity) }
        let staying = Task { await resolver.lookup(Self.tideIdentity) }
        #expect(await transport.waitForPending(1))
        for _ in 0..<20 { await Task.yield() }
        leaving.cancel()
        #expect(await leaving.value == .unknown)

        // A queued identity whose only waiter left is never sent; asked again, it gets its own lookup.
        let queuedAndLeft = Task { await resolver.lookup(band) }
        for _ in 0..<20 { await Task.yield() }
        queuedAndLeft.cancel()
        #expect(await queuedAndLeft.value == .unknown)
        let again = Task { await resolver.lookup(band) }
        for _ in 0..<20 { await Task.yield() }

        #expect(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
        #expect(await staying.value == .match(Self.match(Self.tideIdentity)))
        #expect(await transport.waitForPending(1))
        #expect(transport.answer(status: 200, body: Self.matchBody(band)))
        #expect(await again.value == .match(Self.match(band)))
        #expect(transport.requests.count == 2)
    }

    @Test func aSourceListWithoutSpotifyDropsMatchesAndAnswersStillOnTheirWay() async {
        let transport = ScriptedTransport(holding: true)
        let resolver = Self.resolver(transport)
        let pending = Task { await resolver.lookup(Self.tideIdentity) }
        #expect(await transport.waitForPending(1))
        let epoch = resolver.epoch
        resolver.sourcesDidChange(.off)
        #expect(resolver.epoch == epoch + 1)
        #expect(await pending.value == .unknown)
        #expect(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
        for _ in 0..<50 { await Task.yield() }
        #expect(resolver.cached(Self.tideIdentity) == nil)
        #expect(await resolver.lookup(Self.tideIdentity) == .unknown)
        // The same list again changes nothing.
        resolver.sourcesDidChange(.off)
        #expect(resolver.epoch == epoch + 1)
    }

    // MARK: Views

    @Test func aCoverThatShowsStaysAndSpotifyArtIsThereForTheNextView() async throws {
        let transport = ScriptedTransport(holding: true)
        let (loader, resolver) = Self.pair(transport)
        let slot = ArtworkSlot()
        let task = Task { await slot.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64) }
        #expect(await transport.waitForPending(2))
        #expect(transport.answer(host: "img.test", status: 200, data: Self.png(.systemTeal)))
        #expect(await Self.eventually { slot.image != nil })
        #expect(try Self.color(of: slot.image) == .teal)
        #expect(slot.match == nil)
        #expect(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
        #expect(await transport.waitForPending(1))
        #expect(transport.answer(host: "i.scdn.co", status: 200, data: Self.png(.systemRed)))
        await task.value
        // Never swapped while it shows.
        #expect(try Self.color(of: slot.image) == .teal)
        #expect(slot.match == nil)

        // The next view of it: Spotify art at once, attributed, no request.
        let again = ArtworkSlot()
        let before = transport.requests.count
        await again.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64)
        #expect(try Self.color(of: again.image) == .red)
        #expect(again.match == Self.match(Self.tideIdentity))
        #expect(transport.requests.count == before)
    }

    @Test func aSpotifyImageThatDoesNotDecodeOrAMissKeepsTheCover() async throws {
        for spotify in ["broken", "miss", "offline"] {
            let transport = ScriptedTransport()
            transport.reply(host: "img.test", status: 200, data: Self.png(.systemTeal))
            switch spotify {
            case "broken":
                transport.reply(path: "/api/artwork/spotify", status: 200, body: Self.matchBody(Self.tideIdentity))
                transport.reply(host: "i.scdn.co", status: 200, data: Data("not an image".utf8))
            case "miss":
                transport.reply(path: "/api/artwork/spotify", status: 404, body: #"{"error":"no_match"}"#)
            default:
                transport.offlinePaths = ["/api/artwork/spotify"]
            }
            let (loader, resolver) = Self.pair(transport)
            let slot = ArtworkSlot()
            await slot.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64)
            #expect(try Self.color(of: slot.image) == .teal, "\(spotify)")
            #expect(slot.match == nil)
        }
    }

    @Test func aSlowCoverNeverHoldsBackOrReplacesSpotifyArt() async throws {
        let transport = ScriptedTransport(holding: true)
        let (loader, resolver) = Self.pair(transport)
        let slot = ArtworkSlot()
        let task = Task { await slot.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64) }
        #expect(await transport.waitForPending(2))
        #expect(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
        #expect(await transport.waitForPending(2))
        #expect(transport.answer(host: "i.scdn.co", status: 200, data: Self.png(.systemRed)))
        #expect(await Self.eventually { slot.image != nil })
        #expect(try Self.color(of: slot.image) == .red)
        #expect(transport.answer(host: "img.test", status: 200, data: Self.png(.systemTeal)))
        await task.value
        #expect(try Self.color(of: slot.image) == .red)
        #expect(slot.match != nil)
    }

    @Test func spotifyArtArrivingAfterSpotifyStoppedCountingIsNotShown() async throws {
        let transport = ScriptedTransport(holding: true)
        let (loader, resolver) = Self.pair(transport)
        transport.reply(host: "img.test", status: 200, data: Self.png(.systemTeal))
        let slot = ArtworkSlot()
        let task = Task { await slot.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64) }
        #expect(await transport.waitForPending(1))
        #expect(await Self.eventually { slot.image != nil })
        #expect(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
        #expect(await transport.waitForPending(1))
        // Spotify switched off while its image is on the way.
        resolver.sourcesDidChange(.off)
        #expect(transport.answer(host: "i.scdn.co", status: 200, data: Self.png(.systemRed)))
        await task.value
        #expect(try Self.color(of: slot.image) == .teal)
        #expect(slot.match == nil)
    }

    @Test func aReplacedRequestsLateSpotifyArtNeverLands() async throws {
        let transport = ScriptedTransport(holding: true)
        let (loader, resolver) = Self.pair(transport)
        transport.reply(host: "i.scdn.co", status: 200, data: Self.png(.systemRed))
        let band = ArtworkIdentity.artist("Band")!
        let slot = ArtworkSlot()
        // Two covers still on their way, so each show's lookup is a view's and both are asked for.
        let first = Task { await slot.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64) }
        try #require(await transport.waitForPending(2))
        let other = URL(string: "https://other.test/cover.png")!
        let second = Task { await slot.show(other, identity: band, using: loader, resolver: resolver, pixels: 64) }
        try #require(await transport.waitForPending(4))
        first.cancel()
        // The replaced request's match (and cover) answer first, then the second's miss and cover.
        try #require(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
        try #require(transport.answer(host: "img.test", status: 200, data: Self.png(.systemRed)))
        await first.value
        #expect(slot.image == nil)
        #expect(slot.match == nil)
        try #require(transport.answer(status: 404, body: #"{"error":"no_match"}"#))
        try #require(transport.answer(host: "other.test", status: 200, data: Self.png(.systemTeal)))
        await second.value
        #expect(try Self.color(of: slot.image) == .teal)
        #expect(slot.match == nil)
    }

    @Test func aFreshShowBringsSpotifyArtBackOnceAnOffAnswersPauseRunsOut() async throws {
        let transport = ScriptedTransport()
        transport.reply(host: "img.test", status: 200, data: Self.png(.systemTeal))
        transport.reply(host: "i.scdn.co", status: 200, data: Self.png(.systemRed))
        transport.reply(path: "/api/artwork/spotify", status: 503, body: #"{"error":"spotify_off"}"#)
        let clock = TestClock()
        let loader = ArtworkLoader(transport: transport, server: Self.serverA)
        let resolver = Self.resolver(transport, clock: clock)
        func show() async -> ArtworkSlot {
            let slot = ArtworkSlot()
            await slot.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64)
            return slot
        }
        #expect(try Self.color(of: await show().image) == .teal)
        #expect(!resolver.isAvailable)
        transport.reply(path: "/api/artwork/spotify", status: 200, body: Self.matchBody(Self.tideIdentity))
        // Within the pause a fresh show asks nothing.
        #expect(try Self.color(of: await show().image) == .teal)
        #expect(transport.requests.count == 1)

        clock.now += 11 * 60
        // The first show asks again (its cover is in memory and stays); the next has Spotify's art.
        #expect(try Self.color(of: await show().image) == .teal)
        #expect(transport.requests.count == 2)
        let after = await show()
        #expect(try Self.color(of: after.image) == .red)
        #expect(after.match == Self.match(Self.tideIdentity))
        #expect(transport.requests.count == 2)

        // A source list without Spotify keeps it off whatever the clock says.
        resolver.sourcesDidChange(.off)
        clock.now += 60 * 60
        let gated = await show()
        #expect(try Self.color(of: gated.image) == .teal)
        #expect(gated.match == nil)
        #expect(transport.requests.count == 2)
    }

    @Test func noSpotifyImageIsFetchedOnceTheServerSpotifyOrTheTaskMovedOnDuringTheLookup() async {
        let image = URL(string: "https://i.scdn.co/image/\(Self.hash)")!
        for change in ["server", "cancel", "off"] {
            let transport = ScriptedTransport(holding: true)
            transport.reply(host: "img.test", status: 200, data: Self.png(.systemTeal))
            transport.reply(host: "i.scdn.co", status: 200, data: Self.png(.systemRed))
            let (loader, resolver) = Self.pair(transport)
            let slot = ArtworkSlot()
            let task = Task {
                await slot.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64)
            }
            #expect(await transport.waitForPending(1))
            switch change {
            case "server": loader.serverDidChange(to: Self.serverB)  // the resolver's answer still arrives
            case "cancel": task.cancel()
            default: resolver.sourcesDidChange(.off)
            }
            #expect(transport.answer(status: 200, body: Self.matchBody(Self.tideIdentity)))
            await task.value
            for _ in 0..<50 { await Task.yield() }
            #expect(transport.count(host: "i.scdn.co") == 0, "\(change)")
            #expect(loader.cached(image, pixels: 64) == nil, "\(change)")
            #expect(slot.match == nil, "\(change)")
        }
    }

    @Test func anAlreadyCancelledShowNeitherPublishesNorRetiresTheLatestRequest() async throws {
        let transport = ScriptedTransport(holding: true)
        transport.reply(path: "/api/artwork/spotify", status: 200, body: Self.matchBody(Self.tideIdentity))
        transport.reply(host: "i.scdn.co", status: 200, data: Self.png(.systemRed))
        let (loader, resolver) = Self.pair(transport)
        // Spotify art for Tide known and decoded: a show would publish it at once.
        let warm = ArtworkSlot()
        await warm.show(nil, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64)
        #expect(try Self.color(of: warm.image) == .red)

        let slot = ArtworkSlot()
        let latest = Task { await slot.show(URL(string: "https://img.test/other.png")!, using: loader, pixels: 64) }
        #expect(await transport.waitForPending(1))
        let stale = Task {
            await slot.show(Self.cover, identity: Self.tideIdentity, using: loader, resolver: resolver, pixels: 64)
        }
        stale.cancel()
        await stale.value
        #expect(slot.image == nil)
        #expect(transport.answer(host: "img.test", status: 200, data: Self.png(.systemTeal)))
        await latest.value
        #expect(try Self.color(of: slot.image) == .teal)
        #expect(slot.match == nil)
    }

    @Test func theLockScreenTakesSpotifyArtAndDropsItWhenSpotifyStopsCounting() async throws {
        let transport = ScriptedTransport()
        transport.reply(host: "img.test", status: 200, data: Self.png(.systemTeal))
        transport.reply(path: "/api/artwork/spotify", status: 200, body: Self.matchBody(Self.tideIdentity))
        transport.reply(host: "i.scdn.co", status: 200, data: Self.png(.systemRed))
        let (loader, resolver) = Self.pair(transport)
        let artwork = NowPlayingArtwork(loader: loader, resolver: resolver)
        let delivered = Mutex<[UIImage]>([])
        // Nothing else to show: Spotify's art is delivered when it loads.
        #expect(artwork.show(nil, identity: Self.tideIdentity) { image in delivered.withLock { $0.append(image) } } == nil)
        #expect(await Self.eventually { artwork.match != nil })
        #expect(try Self.color(of: artwork.image) == .red)
        #expect(try Self.color(of: delivered.withLock { $0.last }) == .red)
        // Known and in memory, it comes before a cover that is in memory too.
        _ = await loader.image(for: Self.cover, pixels: NowPlayingArtwork.pixels)
        #expect(try Self.color(of: artwork.show(Self.cover, identity: Self.tideIdentity) { _ in }) == .red)
        #expect(artwork.match != nil)

        resolver.sourcesDidChange(.off)
        let image = artwork.show(Self.cover, identity: Self.tideIdentity) { _ in }
        #expect(try Self.color(of: image) == .teal)
        #expect(artwork.match == nil)
    }

    // MARK: Helpers

    private static func resolver(_ transport: ScriptedTransport, clock: TestClock = TestClock(),
                                 limits: SpotifyArtworkResolver.Limits = .init()) -> SpotifyArtworkResolver {
        SpotifyArtworkResolver(api: { ReefAPI(server: serverA, transport: transport) }, limits: limits,
                               now: { clock.now })
    }

    private static func pair(_ transport: ScriptedTransport) -> (ArtworkLoader, SpotifyArtworkResolver) {
        (ArtworkLoader(transport: transport, server: serverA), resolver(transport))
    }

    private static func spotifyID(_ identity: ArtworkIdentity) -> String {
        identity.spotifyID ?? String((identity.kind.rawValue + identity.title + "0000000000000000000000")
            .filter { $0.isLetter || $0.isNumber }.prefix(22))
    }

    private static func match(_ identity: ArtworkIdentity) -> SpotifyArtworkMatch {
        try! JSONDecoder().decode(SpotifyArtworkMatch.self, from: Data(matchBody(identity).utf8))
    }

    private static func matchBody(_ identity: ArtworkIdentity) -> String {
        let id = spotifyID(identity)
        let object: [String: Any] = ["provider": "spotify", "kind": identity.kind.rawValue, "id": id,
                                     "title": identity.title, "artist": identity.artist ?? identity.title,
                                     "image_url": "https://i.scdn.co/image/\(hash)",
                                     "spotify_url": "https://open.spotify.com/\(identity.kind.rawValue)/\(id)"]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private static func card(_ json: String) throws -> BrowseCard {
        try JSONDecoder().decode(BrowseCard.self, from: Data(json.utf8))
    }

    private static func query(_ request: URLRequest) -> [String: String] {
        Dictionary(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
            .map { ($0.name, $0.value ?? "") } ?? [], uniquingKeysWith: { _, last in last })
    }

    private static func png(_ color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 32, height: 32)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private enum Hue: Equatable {
        case teal, red, other
    }

    /// The image's centre pixel, as one of the two test colours.
    private static func color(of image: UIImage?) throws -> Hue {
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
        let (red, green, blue) = (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
        if red > 180, green < 100, blue < 100 { return .red }
        if red < 120, green > 120, blue > 120 { return .teal }
        return .other
    }

    private static func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }
}

@MainActor
private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
}

@MainActor
private final class ServerBox {
    var server: ServerAddress

    init(_ server: ServerAddress) {
        self.server = server
    }
}

/// Answers from canned replies (by host or path) at once, or holds requests until the test answers them (oldest
/// first) when `holding` and no canned reply fits.
private final class ScriptedTransport: HTTPTransport {
    private struct Reply: Sendable {
        let status: Int
        let data: Data
        let headers: [String: String]
    }

    private struct Pending: Sendable {
        let request: URLRequest
        let continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>
    }

    private struct State {
        var byPath: [String: Reply] = [:]
        var byHost: [String: Reply] = [:]
        var pending: [Pending] = []
        var requests: [URLRequest] = []
        var offline = false
        var offlinePaths: Set<String> = []
    }

    private let holding: Bool
    private let state = Mutex(State())

    init(holding: Bool = false) {
        self.holding = holding
    }

    /// Lookups only (images are fetched through `artworkData`, also recorded).
    var requests: [URLRequest] { state.withLock { $0.requests.filter { $0.url?.path() == "/api/artwork/spotify" } } }
    var pendingCount: Int { state.withLock { $0.pending.count } }
    /// Every request to `host` (images included).
    func count(host: String) -> Int { state.withLock { $0.requests.filter { $0.url?.host() == host }.count } }
    var offline: Bool {
        get { state.withLock { $0.offline } }
        set { state.withLock { $0.offline = newValue } }
    }
    var offlinePaths: Set<String> {
        get { state.withLock { $0.offlinePaths } }
        set { state.withLock { $0.offlinePaths = newValue } }
    }

    func reply(path: String, status: Int, body: String, headers: [String: String] = [:]) {
        state.withLock { $0.byPath[path] = Reply(status: status, data: Data(body.utf8), headers: headers) }
    }

    func reply(host: String, status: Int, data: Data) {
        state.withLock { $0.byHost[host] = Reply(status: status, data: data, headers: [:]) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let canned: Reply?? = state.withLock { state in
            state.requests.append(request)
            if state.offline || state.offlinePaths.contains(url.path()) { return .some(nil) }
            if let reply = state.byHost[url.host() ?? ""] ?? state.byPath[url.path()] { return .some(reply) }
            return holding ? nil : .some(Reply(status: 404, data: Data(), headers: [:]))
        }
        switch canned {
        case .some(.some(let reply)):
            return (reply.data, HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil,
                                                headerFields: reply.headers)!)
        case .some(.none):
            throw URLError(.notConnectedToInternet)
        case .none:
            return try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.pending.append(Pending(request: request, continuation: continuation)) }
            }
        }
    }

    func waitForPending(_ count: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while pendingCount < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return pendingCount >= count
    }

    /// Answers the oldest held lookup (or request to `host`).
    @discardableResult
    func answer(host: String? = nil, status: Int, body: String = "", data: Data? = nil,
                headers: [String: String] = [:]) -> Bool {
        let match = state.withLock { state -> Pending? in
            let index = state.pending.firstIndex { pending in
                if let host { return pending.request.url?.host() == host }
                return pending.request.url?.path() == "/api/artwork/spotify"
            }
            return index.map { state.pending.remove(at: $0) }
        }
        guard let match, let url = match.request.url else { return false }
        match.continuation.resume(returning: (data ?? Data(body.utf8),
                                              HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                              headerFields: headers)!))
        return true
    }
}
