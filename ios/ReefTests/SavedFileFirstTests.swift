import Foundation
import Testing
@testable import Reef

/// A kept song asks for its saved file first (`?saved=<id>`), then its Navidrome copy (`&file=0`, the server's from
/// the kept entry, or the `nd:` path), then its provider: each step at most once per selection, within the retry
/// budget. The path stays what an older server plays, so the query changes nothing there. Nothing is stored here.
@MainActor
struct SavedFileFirstTests {
    private static let keptNoCopy = Track(id: "aaaaaaaaaa1", title: "Kept", artist: "A", duration: 100, kept: true)
    private static let keptWithCopy = Track(id: "aaaaaaaaaa1", title: "Kept", artist: "A", duration: 100,
                                            kept: true, libraryID: "lib7")
    private static let plain = Track(id: "bbbbbbbbbb2", title: "Plain", artist: "B", duration: 100)
    private static let monochrome = Track(id: "mc:9", title: "Lossless", artist: "M", duration: 100, libraryID: "lib9")

    private func path(_ url: URL?) -> String? {
        url?.path(percentEncoded: true)
    }

    private func query(_ url: URL?) -> [String: String] {
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
    }

    /// Fails the current load and lets its retry run.
    private func failAndRetry(_ h: PlaybackHarness, _ message: String = "can't decode") async -> Bool {
        let loads = h.engine.loads.count
        h.engine.emit(.failed(message))
        guard await waitUntil({ h.sleeper.pendingCount == 1 }) else { return false }
        h.sleeper.fireAll()
        return await waitUntil { h.engine.loads.count == loads + 1 }
    }

    @Test func theStreamURLCarriesTheSavedQuery() {
        let api = ReefAPI(server: PlaybackHarness.server, transport: FakeTransport())
        #expect(api.streamURL(for: "nd:lib7", saved: "aaaaaaaaaa1").absoluteString
                == "http://reef.test:5274/api/stream/nd%3Alib7?saved=aaaaaaaaaa1")
        #expect(api.streamURL(for: "aaaaaaaaaa1", fresh: "f", saved: "aaaaaaaaaa1", skipSavedFile: true).query()
                == "file=0&fresh=f&saved=aaaaaaaaaa1")
        #expect(api.streamURL(for: "sc:1", saved: "sc:1").query() == "saved=sc%3A1")
        #expect(api.streamURL(for: "aaaaaaaaaa1").query() == nil)
    }

    @Test func aKeptSongAsksForItsSavedFileFirstEvenWithoutALibraryIDOrPolicy() {
        for policy in [nil, TestPolicies.policy(), TestPolicies.policy(library: false), TestPolicies.olderServer()] {
            let h = PlaybackHarness()
            h.controller.updatePolicy(policy, for: PlaybackHarness.server)
            h.controller.play([Self.keptNoCopy], startingAt: 0)
            #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1")
            #expect(query(h.engine.lastURL) == ["saved": "aaaaaaaaaa1"])
        }
    }

    @Test func aLibraryCopyNeverBypassesTheSavedFile() {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        h.controller.play([Self.keptWithCopy], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib7")
        #expect(query(h.engine.lastURL) == ["saved": "aaaaaaaaaa1"])
    }

    @Test func songsTheServerSaysArentKeptAndLibraryTracksStreamAsBefore() {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        for track in [Track(id: "nd:two", title: "Two", artist: "B", duration: 200),
                      Track(id: "cccccccccc3", title: "Unkept", artist: "C", duration: 100, kept: false)] {
            h.controller.play([track], startingAt: 0)
            #expect(h.engine.lastURL?.query() == nil, "\(track.id)")
        }
    }

    @Test func aSongWhoseKeptStateIsUnknownAsksTheServer() {
        // A session restored from before `kept` was stored, or a row the server didn't mark.
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        h.controller.play([Self.plain], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/bbbbbbbbbb2")
        #expect(query(h.engine.lastURL) == ["saved": "bbbbbbbbbb2"])
    }

    @Test func anActualKeptSongsRowPlaysItsSavedFileBeforeNavidromeHasScannedIt() async throws {
        // What `/api/history` sends: the kept entry as stored (`kept_at`, `file`), no `kept` and no `nd_id` yet.
        let transport = FakeTransport()
        transport.responses["/api/history"] = (200, #"[{"id":"oSeP_Fx7Ctw","title":"Kept","channel":"Artist","duration":215,"source":"yt","file":"/storage/emulated/0/Music/Reef/Artist - Kept.opus","kept_at":1765750000}]"#)
        let rows = try await ReefAPI(server: PlaybackHarness.server, transport: transport).keptTracks()
        #expect(rows.map(\.kept) == [true] && rows.map(\.libraryID) == [nil])
        for policy in [nil, TestPolicies.policy()] {
            let h = PlaybackHarness()
            h.controller.updatePolicy(policy, for: PlaybackHarness.server)
            h.controller.play(rows, startingAt: 0)
            #expect(path(h.engine.lastURL) == "/api/stream/oSeP_Fx7Ctw")
            #expect(query(h.engine.lastURL) == ["saved": "oSeP_Fx7Ctw"])
        }
    }

    @Test func turningLibraryPlaybackOffTurnsTheSavedFileOff() {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(preferLibrary: false), for: PlaybackHarness.server)
        h.controller.play([Self.keptWithCopy], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1")
        #expect(h.engine.lastURL?.query() == nil)
    }

    @Test func aFileThatDoesntPlayIsFollowedByTheLibraryCopyThenTheProviderWithoutLoops() async {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        h.controller.play([Self.keptWithCopy, Self.plain], startingAt: 0)
        h.engine.emit(.ready(duration: 100))

        // The file (or whatever the server sent for it) failed: the copy, never the file again.
        #expect(await failAndRetry(h))
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib7")
        #expect(query(h.engine.lastURL)["saved"] == "aaaaaaaaaa1" && query(h.engine.lastURL)["file"] == "0")
        #expect(h.controller.isStreamingLibraryCopy)

        // The copy failed: the provider, with no saved query left.
        #expect(await failAndRetry(h))
        #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1")
        #expect(query(h.engine.lastURL)["saved"] == nil && query(h.engine.lastURL)["file"] == nil)
        #expect(!h.controller.isStreamingLibraryCopy)

        // The provider's own retry, then the budget ends: no step comes back.
        #expect(await failAndRetry(h))
        #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1" && query(h.engine.lastURL)["saved"] == nil)
        h.engine.emit(.failed("gone"))
        #expect(h.controller.status == .failed("gone"))
        #expect(h.engine.loads.count == 4)

        // A new selection starts again from the file.
        h.controller.next()
        h.controller.previous()
        #expect(query(h.engine.lastURL) == ["saved": "aaaaaaaaaa1"])
    }

    @Test func withoutALibraryIDTheRetryLetsTheServerFindTheCopy() async {
        let h = PlaybackHarness()
        h.controller.play([Self.keptNoCopy], startingAt: 0)
        #expect(await failAndRetry(h))
        #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1")
        #expect(query(h.engine.lastURL)["file"] == "0" && query(h.engine.lastURL)["saved"] == "aaaaaaaaaa1")
        #expect(await failAndRetry(h))
        #expect(query(h.engine.lastURL)["saved"] == nil)
    }

    @Test func aKeptSongOfASourceTurnedOffStillTriesItsSavedCopy() async {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(sources: ["yt"]), for: PlaybackHarness.server)
        let song = Track(id: "sc:8", title: "Off", artist: "M", duration: 100, kept: true)
        h.controller.play([song], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/sc%3A8" && query(h.engine.lastURL) == ["saved": "sc:8"])
        #expect(await failAndRetry(h))
        #expect(query(h.engine.lastURL)["file"] == "0")
        // Nothing saved plays: the source stays off, nothing more is loaded.
        h.engine.emit(.failed("not found"))
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })
        h.sleeper.fireAll()
        #expect(await waitUntil {
            if case .failed(let message) = h.controller.status { return message.contains("turned off") }
            return false
        })
        #expect(h.engine.loads.count == 2)
    }

    @Test func aRetiredSongTriesItsFileThenItsCopyAndNeverItsProvider() async {
        for policy in [TestPolicies.policy(), TestPolicies.olderServer(), nil] {
            let h = PlaybackHarness()
            h.controller.updatePolicy(policy, for: PlaybackHarness.server)
            h.controller.play([Self.monochrome], startingAt: 0)
            #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib9" && query(h.engine.lastURL) == ["saved": "mc:9"])
            #expect(await failAndRetry(h))
            #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib9" && query(h.engine.lastURL)["file"] == "0")
            h.engine.emit(.failed("copy gone"))
            #expect(await waitUntil { h.sleeper.pendingCount == 1 })
            h.sleeper.fireAll()
            #expect(await waitUntil {
                if case .failed = h.controller.status { return true }
                return false
            })
            #expect(h.engine.loads.count == 2)
            #expect(!h.engine.loads.contains { path($0.url) == "/api/stream/mc%3A9" })
        }
    }

    @Test func aRestoredSessionRemembersThatASongIsKept() throws {
        let stored = PlaybackSession.StoredTrack(Self.keptNoCopy)
        let decoded = try JSONDecoder().decode(PlaybackSession.StoredTrack.self,
                                               from: JSONEncoder().encode(stored))
        #expect(decoded.track?.kept == true)
        // A session saved before `kept` was stored still restores.
        let old = #"{"id":"aaaaaaaaaa1","title":"t","artist":"a","artists":[],"explicit":false}"#
        let legacy = try JSONDecoder().decode(PlaybackSession.StoredTrack.self, from: Data(old.utf8))
        #expect(legacy.track?.kept == nil)
    }
}
