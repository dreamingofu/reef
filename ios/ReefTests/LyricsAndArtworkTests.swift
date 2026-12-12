import Foundation
import Testing
import UIKit
@testable import Reef

/// Lyrics parsing and loading, and the lock-screen cover: answers for a track or server no longer showing are
/// dropped.
@MainActor
struct LyricsAndArtworkTests {
    private static let track = Track(id: "aaaaaaaaaa1", title: "Song & Co", artist: "Band", album: "Album",
                                     duration: 181.6)
    private static let other = Track(id: "bbbbbbbbbb2", title: "Other", artist: "Band")

    // MARK: Parsing

    @Test func lrcLinesParseWithSeveralStampsOffsetsAndWordTimingRemoved() {
        let lrc = """
        [ar:Band]
        [00:10.50]Second
        [00:01.2][00:20]Chorus
        [01:02.345]  <01:02.345>Word <01:03.000>timed
        not a line
        [offset:+500]
        [00:05]
        [xx:10]Broken
        """
        let lines = LyricLine.parseLRC(lrc)
        #expect(lines.map(\.text) == ["Chorus", "", "Second", "Chorus", "Word timed"])
        // [offset:+500] makes every line appear half a second sooner (clamped at 0).
        let expected = [0.7, 4.5, 10.0, 19.5, 61.845]
        #expect(lines.count == expected.count)
        #expect(zip(lines.map(\.time), expected).allSatisfy { abs($0 - $1) < 1e-9 })
        #expect(LyricLine.parseLRC("[00:03]Late\n[offset:-1000]")[0].time == 4)
    }

    @Test func answersBecomeSyncedPlainInstrumentalOrNone() {
        #expect(Lyrics(LyricsAnswer(synced: "[00:01]A\n[00:02]B", plain: "A\nB")) ==
                .synced([LyricLine(time: 1, text: "A"), LyricLine(time: 2, text: "B")], offset: 0))
        #expect(Lyrics(LyricsAnswer(synced: nil, plain: "A\nB")) == .plain(["A", "B"]))
        // Synced text without a usable stamp shows as plain text.
        #expect(Lyrics(LyricsAnswer(synced: "[bad]A\nB", plain: nil)) == .plain(["[bad]A", "B"]))
        #expect(Lyrics(LyricsAnswer(synced: nil, plain: nil, instrumental: true)) == .instrumental)
        #expect(Lyrics(LyricsAnswer(synced: nil, plain: "  ")) == .none)
        #expect(Lyrics(nil) == .none)
    }

    @Test func theActiveLineAndSeekTimeFollowTheOffset() {
        let lyrics = Lyrics(LyricsAnswer(synced: "[00:10]A\n[00:20]B", plain: nil, offsetMilliseconds: 2000))
        // + offset: lyrics come later.
        #expect(lyrics.activeLine(at: 11) == nil)
        #expect(lyrics.activeLine(at: 12) == 0)
        #expect(lyrics.activeLine(at: 21.9) == 0)
        #expect(lyrics.activeLine(at: 22) == 1)
        #expect(lyrics.seekTime(ofLine: 1) == 22)
        #expect(lyrics.seekTime(ofLine: 2) == nil)
        #expect(Lyrics.plain(["x"]).activeLine(at: 5) == nil)
    }

    @Test func lyricsAnswersMustCarryTheirFields() throws {
        let decoder = JSONDecoder()
        #expect(throws: (any Error).self) { try decoder.decode(LyricsAnswer.self, from: Data("{}".utf8)) }
        #expect(throws: (any Error).self) {
            try decoder.decode(LyricsAnswer.self, from: Data(#"{"synced":null,"plain":"x"}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try decoder.decode(LyricsAnswer.self, from: Data(#"{"synced":1,"plain":null,"instrumental":false}"#.utf8))
        }
        let answer = try decoder.decode(LyricsAnswer.self, from: Data(
            #"{"synced":"[00:01]A","plain":null,"instrumental":false,"provider":"navidrome","offset_ms":-250,"words":[[]]}"#.utf8))
        #expect(answer == LyricsAnswer(synced: "[00:01]A", plain: nil, provider: "navidrome", offsetMilliseconds: -250))
    }

    // MARK: Loading

    @Test func theLyricsRequestSendsTheTrackAsHints() async throws {
        let gate = GatedTransport()
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let model = LyricsModel()
        model.load(Self.track, using: api)
        #expect(await gate.waitForRequests(1))
        let url = try #require(gate.requests.first?.url)
        #expect(url.path(percentEncoded: true) == "/api/lyrics/aaaaaaaaaa1")
        #expect(url.query(percentEncoded: true) == "album=Album&artist=Band&duration=182&title=Song%20%26%20Co")
        #expect(gate.fail(host: "reef.test", path: "/api/lyrics/aaaaaaaaaa1", status: 404))
        #expect(await waitUntil { model.state(for: Self.track, on: PlaybackHarness.server) == .loaded(.none) })
    }

    @Test func aDurationNoIntegerHoldsIsLeftOutOfTheHints() async throws {
        for duration in [1e300, -1e300, .infinity, .nan] {
            let gate = GatedTransport()
            let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
            let track = Track(id: "aaaaaaaaaa1", title: "T", artist: "A", duration: duration)
            let request = Task { try await api.lyrics(for: track) }
            #expect(await gate.waitForRequests(1), "\(duration)")
            let query = try #require(gate.requests.first?.url?.query(percentEncoded: true))
            #expect(query == "artist=A&title=T", "\(duration)")
            #expect(gate.fail(host: "reef.test", path: "/api/lyrics/aaaaaaaaaa1", status: 404))
            #expect(try await request.value == nil)
        }
        // A normal one still goes, rounded.
        let gate = GatedTransport()
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let request = Task { try await api.lyrics(for: Track(id: "aaaaaaaaaa1", title: "T", artist: "A", duration: 199.5)) }
        #expect(await gate.waitForRequests(1))
        #expect(gate.requests.first?.url?.query(percentEncoded: true) == "artist=A&duration=200&title=T")
        #expect(gate.fail(host: "reef.test", path: "/api/lyrics/aaaaaaaaaa1", status: 404))
        _ = try await request.value
    }

    @Test func aLateAnswerForAnotherTrackOrServerIsDropped() async {
        let gate = GatedTransport()
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let model = LyricsModel()
        model.load(Self.track, using: api)
        #expect(await gate.waitForRequests(1))
        model.load(Self.other, using: api)
        #expect(await gate.waitForRequests(2))
        #expect(model.state(for: Self.track, on: PlaybackHarness.server) == .loading)

        #expect(gate.succeed(host: "reef.test", path: "/api/lyrics/aaaaaaaaaa1",
                             body: #"{"synced":null,"plain":"old","instrumental":false}"#))
        for _ in 0..<20 { await Task.yield() }
        #expect(model.state(for: Self.other, on: PlaybackHarness.server) == .loading)
        #expect(gate.succeed(host: "reef.test", path: "/api/lyrics/bbbbbbbbbb2",
                             body: #"{"synced":null,"plain":"new","instrumental":false}"#))
        #expect(await waitUntil { model.state(for: Self.other, on: PlaybackHarness.server) == .loaded(.plain(["new"])) })

        // A server change forgets it, and a late answer from before doesn't come back.
        model.load(Self.track, using: api)
        #expect(await gate.waitForRequests(1))
        model.reset()
        #expect(gate.succeed(host: "reef.test", path: "/api/lyrics/aaaaaaaaaa1",
                             body: #"{"synced":null,"plain":"stale","instrumental":false}"#))
        for _ in 0..<20 { await Task.yield() }
        #expect(model.state == .idle)
        #expect(model.state(for: Self.track, on: ServerAddress("http://b.test")!) == .loading)
    }

    @Test func aFailureOffersRetryAndAMalformedAnswerFails() async {
        let gate = GatedTransport()
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let model = LyricsModel()
        model.load(Self.track, using: api)
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "reef.test", path: "/api/lyrics/aaaaaaaaaa1", body: "{}"))
        #expect(await waitUntil {
            if case .failed = model.state { return true }
            return false
        })
        // Retry asks again.
        model.load(Self.track, using: api, force: true)
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "reef.test", path: "/api/lyrics/aaaaaaaaaa1",
                             body: #"{"synced":null,"plain":null,"instrumental":true,"provider":"lrclib","offset_ms":0}"#))
        #expect(await waitUntil { model.state == .loaded(.instrumental) })
        #expect(gate.requests.count == 2)
    }

    @Test func aPlaceholderHasNoLyricsWithoutAsking() {
        let gate = GatedTransport()
        let model = LyricsModel()
        model.load(Track(id: "pq:0123abcd", title: "x", artist: "y"), using: ReefAPI(server: PlaybackHarness.server,
                                                                                      transport: gate))
        #expect(model.state == .loaded(.none))
        #expect(gate.requests.isEmpty)
    }

    // MARK: Lock-screen cover

    @Test func aCoverArrivingAfterTheTrackChangedIsDropped() async {
        let gate = GatedTransport()
        let loader = ArtworkLoader(transport: gate)
        let artwork = NowPlayingArtwork(loader: loader)
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let first = api.artworkURL(for: "aaaaaaaaaa1", size: 600)
        let second = api.artworkURL(for: "bbbbbbbbbb2", size: 600)
        let delivered = ImageLog()

        #expect(artwork.show(first) { delivered.images.append($0) } == nil)
        #expect(await gate.waitForRequests(1))
        #expect(artwork.show(second) { delivered.images.append($0) } == nil)
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "reef.test", path: "/api/art/aaaaaaaaaa1", data: Fixtures.png))
        for _ in 0..<20 { await Task.yield() }
        #expect(delivered.images.isEmpty)
        #expect(artwork.image == nil)

        #expect(gate.succeed(host: "reef.test", path: "/api/art/bbbbbbbbbb2", data: Fixtures.png))
        #expect(await waitUntil { delivered.images.count == 1 })
        #expect(artwork.image != nil)

        // Going back to the first cover: cached by the shared loader, shown at once without a request.
        let requests = gate.requests.count
        #expect(artwork.show(first) { delivered.images.append($0) } != nil)
        #expect(gate.requests.count == requests)
        // The same URL again reuses the image; nil clears it.
        #expect(artwork.show(first) { _ in } != nil)
        #expect(artwork.show(nil) { _ in } == nil)
    }

    @Test func theLockScreenGetsAlbumArtworkAndCommandAvailability() {
        let h = PlaybackHarness()
        h.controller.play([Track(id: "aaaaaaaaaa1", title: "", artist: "A", album: "Al", duration: 100)], startingAt: 0)
        let snapshot = h.nowPlaying.latest
        #expect(snapshot?.title == "Untitled")
        #expect(snapshot?.album == "Al")
        #expect(snapshot?.artworkURL?.absoluteString == "http://reef.test:5274/api/art/aaaaaaaaaa1?size=600")
        #expect(snapshot?.canSeek == true)
        #expect(snapshot?.hasNext == false)
        h.controller.setRepeatMode(.all)
        #expect(h.nowPlaying.latest?.hasNext == true)

        h.controller.play([Track(id: "pq:0123abcd", title: "P", artist: "A")], startingAt: 0)
        #expect(h.nowPlaying.latest?.artworkURL == nil)
        #expect(h.nowPlaying.latest?.canSeek == false)
    }
}

@MainActor
private final class ImageLog {
    var images: [UIImage] = []
}
