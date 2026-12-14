import Foundation
import Testing
@testable import Reef

/// What actually streams: library copies (`nd_id`) when the server allows them, the canonical id otherwise (and as
/// a one-time fallback), never a disabled source; import placeholders matched with `/api/match` first.
@MainActor
struct PlaybackSourceTests {
    private static let kept = Track(id: "aaaaaaaaaa1", title: "Kept", artist: "A", duration: 100, libraryID: "lib7")
    private static let monochrome = Track(id: "mc:9", title: "Lossless", artist: "M", duration: 100, libraryID: "lib9")
    private static let plain = Track(id: "bbbbbbbbbb2", title: "Plain", artist: "B", duration: 100)
    private static let placeholder = Track(id: "pq:0123abcd", title: "Imported", artist: "Band", duration: 201,
                                           matchKey: "band - imported")
    private static let matchBody = #"{"track":{"id":"cccccccccc3","title":"Imported","channel":"Band","duration":200},"score":0.9,"key":"band - imported","manual":false,"cached":false}"#

    private func path(_ url: URL?) -> String? {
        url?.path(percentEncoded: true)
    }

    // MARK: Library copies

    @Test func aKeptTrackStreamsItsLibraryCopyButStaysCanonical() {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        h.controller.play([Self.kept], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib7")
        #expect(h.controller.currentTrack?.id == "aaaaaaaaaa1")
        #expect(h.controller.isStreamingLibraryCopy)
        // Lock-screen art is the canonical track's.
        #expect(h.nowPlaying.latest?.artworkURL?.path(percentEncoded: true) == "/api/art/aaaaaaaaaa1")
    }

    @Test func theCanonicalIDStreamsWhenTheServerDoesNotAllowLibraryCopies() {
        let cases: [(String, StreamPolicy?)] = [
            ("unknown", nil),
            ("prefer_library off", TestPolicies.policy(preferLibrary: false)),
            ("library disabled", TestPolicies.policy(library: false)),
        ]
        for (name, policy) in cases {
            let h = PlaybackHarness()
            h.controller.updatePolicy(policy, for: PlaybackHarness.server)
            h.controller.play([Self.kept], startingAt: 0)
            #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1", "\(name)")
            #expect(!h.controller.isStreamingLibraryCopy, "\(name)")
        }
    }

    @Test func aPolicyForAnotherServerIsIgnoredAndAServerChangeForgetsIt() {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(), for: ServerAddress("http://other.test")!)
        #expect(h.controller.policy == nil)
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        // Stopping (or emptying the queue) keeps what this server allows.
        h.controller.stop()
        #expect(h.controller.policy != nil)
        h.controller.serverDidChange(to: ReefAPI(server: ServerAddress("http://other.test")!, transport: FakeTransport()))
        #expect(h.controller.policy == nil)
    }

    @Test func aFailedLibraryCopyFallsBackToTheCanonicalIDOnceWithinTheRetryBudget() async {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        h.controller.play([Self.kept, Self.plain], startingAt: 0)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)
        // First the copy without the saved file (which, for all the player knows, is what failed), then the
        // canonical id.
        h.engine.emit(.failed("saved file or copy failed"))
        #expect(h.controller.status == .retrying(attempt: 1))
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })
        h.sleeper.fireAll()
        #expect(await waitUntil { h.engine.loads.count == 2 })
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib7")
        #expect(h.engine.lastURL?.query()?.contains("file=0") == true)
        h.engine.emit(.failed("library copy gone"))
        #expect(h.controller.status == .retrying(attempt: 2))
        #expect(await waitUntil { h.sleeper.pendingCount == 1 })
        h.sleeper.fireAll()
        #expect(await waitUntil { h.engine.loads.count == 3 })
        #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1")
        #expect(!h.controller.isStreamingLibraryCopy)

        // The canonical stream failing too never flips back to the copy, and the budget still ends.
        for attempt in 3...3 {
            h.engine.emit(.failed("still failing"))
            #expect(await waitUntil { h.sleeper.pendingCount == 1 })
            h.sleeper.fireAll()
            #expect(await waitUntil { h.engine.loads.count == attempt + 1 })
            #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1")
        }
        h.engine.emit(.failed("gone"))
        #expect(h.controller.status == .failed("gone"))
        #expect(h.controller.currentIndex == 0)

        // A new selection of the same song tries its copy again.
        h.controller.next()
        h.controller.previous()
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib7")
    }

    @Test func aDisabledSourceIsNeverStreamed() {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(sources: ["yt"]), for: PlaybackHarness.server)
        h.controller.play([Track(id: "sc:8", title: "Off", artist: "M", duration: 100)], startingAt: 0)
        #expect(h.engine.loads.isEmpty)
        guard case .failed(let message) = h.controller.status else {
            Issue.record("Expected a failure, got \(h.controller.status)")
            return
        }
        #expect(message.contains("turned off"))
        #expect(!h.controller.wantsToPlay)
        // Play again says the same, still without a load.
        h.controller.play()
        #expect(h.engine.loads.isEmpty)
    }

    @Test func eachProviderStreamsItsOwnIDWhileTheServerHasIt() {
        for song in [Self.plain, Track(id: "sc:242136202", title: "t", artist: "a"),
                     Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "t", artist: "a"),
                     Track(id: "ap:1440857781", title: "t", artist: "a")] {
            for policy in [TestPolicies.policy(), TestPolicies.olderServer()] {
                #expect(policy.streamID(for: song, libraryCopyFailed: false) == song.id)
            }
            #expect(TestPolicies.policy(sources: []).streamID(for: song, libraryCopyFailed: false) == nil)
        }
    }

    // MARK: Retired providers

    @Test(arguments: ["mc", "js", "bg", "ml", "gn", "am", "dz", "qb", "td"])
    func aRetiredProvidersSongOnlyEverPlaysASavedCopy(key: String) {
        let saved = Track(id: "\(key):9", title: "t", artist: "a", kept: true, libraryID: "lib9")
        let unscanned = Track(id: "\(key):9", title: "t", artist: "a", kept: true)
        let restored = Track(id: "\(key):9", title: "t", artist: "a")  // a saved queue doesn't say
        let unsaved = Track(id: "\(key):9", title: "t", artist: "a", kept: false)

        // A current server: the library's copy whatever prefer_library says, else its own id (the saved file).
        for policy in [TestPolicies.policy(), TestPolicies.policy(preferLibrary: false)] {
            #expect(policy.streamID(for: saved, libraryCopyFailed: false) == "nd:lib9")
            #expect(policy.streamID(for: saved, libraryCopyFailed: true) == "\(key):9")
            #expect(policy.streamID(for: unscanned, libraryCopyFailed: false) == "\(key):9")
            #expect(policy.streamID(for: restored, libraryCopyFailed: false) == "\(key):9")
            #expect(policy.streamID(for: unsaved, libraryCopyFailed: false) == nil)
        }
        #expect(TestPolicies.policy(library: false).streamID(for: saved, libraryCopyFailed: false) == "\(key):9")

        // An older server still lists the provider and would ask it: only the library copy may play there.
        for policy in [TestPolicies.olderServer(), TestPolicies.olderServer(preferLibrary: false)] {
            #expect(policy.streamID(for: saved, libraryCopyFailed: false) == "nd:lib9")
            #expect(policy.streamID(for: saved, libraryCopyFailed: true) == nil)
            #expect(policy.streamID(for: unscanned, libraryCopyFailed: false) == nil)
            #expect(policy.streamID(for: unsaved, libraryCopyFailed: false) == nil)
        }

        // The same until the server has said what it is.
        #expect(StreamPolicy.streamID(for: saved, policy: nil, libraryCopyFailed: false) == "nd:lib9")
        #expect(StreamPolicy.streamID(for: saved, policy: nil, libraryCopyFailed: true) == nil)
        #expect(StreamPolicy.streamID(for: restored, policy: nil, libraryCopyFailed: false) == nil)
    }

    @Test func theLibraryFollowsTheServersWordOrAnOlderServersList() {
        let song = Track(id: "nd:lib1", title: "t", artist: "a")
        #expect(TestPolicies.policy().streamID(for: song, libraryCopyFailed: false) == "nd:lib1")
        #expect(TestPolicies.policy(library: false).streamID(for: song, libraryCopyFailed: false) == nil)
        #expect(TestPolicies.olderServer().streamID(for: song, libraryCopyFailed: false) == "nd:lib1")
        #expect(TestPolicies.olderServer(sources: ["yt"]).streamID(for: song, libraryCopyFailed: false) == nil)
    }

    @Test func aRetiredSongWithNothingSavedSaysSoAndLoadsNothing() {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.olderServer(), for: PlaybackHarness.server)
        h.controller.play([Track(id: "js:rjkrTnma", title: "Kesariya", artist: "Pritam", duration: 268)], startingAt: 0)
        #expect(h.engine.loads.isEmpty && !h.controller.wantsToPlay)
        guard case .failed(let message) = h.controller.status else {
            Issue.record("Expected a failure, got \(h.controller.status)")
            return
        }
        #expect(message.contains("no longer plays songs from JioSaavn"))
    }

    @Test func aRetiredSongsFailedCopyIsNeverFollowedByItsProviderOnAnOlderServer() async {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.olderServer(), for: PlaybackHarness.server)
        h.controller.play([Self.monochrome], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib9")
        h.engine.emit(.ready(duration: 100))
        // The saved-file query (ignored by an older server) and then the copy alone: never `mc:9` itself.
        for attempt in 1...2 {
            #expect(await waitUntil { h.engine.loads.count == attempt })
            h.engine.emit(.failed("copy gone"))
            #expect(await waitUntil { h.sleeper.pendingCount == 1 })
            h.sleeper.fireAll()
        }
        #expect(await waitUntil {
            if case .failed = h.controller.status { return true }
            return false
        })
        #expect(h.engine.loads.count == 2)
        #expect(h.engine.loads.allSatisfy { path($0.url) == "/api/stream/nd%3Alib9" })
    }

    @Test func aRetiredSongAsksForItsSavedFileBeforeItsCopyOnACurrentServer() {
        let h = PlaybackHarness()
        h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
        h.controller.play([Self.monochrome], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib9")
        #expect(h.engine.lastURL?.query() == "saved=mc%3A9")
    }

    // MARK: Policy loading

    @Test func thePolicyComesFromSourcesAndSettings() async {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let loader = StreamPolicyLoader()
        let load = Task { await loader.load(using: api, into: h.controller) { PlaybackHarness.server } }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "reef.test", path: "/api/sources",
                             body: #"[{"key":"yt","name":"YouTube","default":true},{"key":"sp","name":"Spotify"}]"#))
        #expect(gate.succeed(host: "reef.test", path: "/api/settings",
                             body: #"{"values":{"prefer_library":true,"yt_personalize":true,"ytmusic":true,"x":1},"schema":[],"library":{"enabled":true}}"#))
        await load.value
        #expect(h.controller.policy == StreamPolicy(enabledSources: ["yt", "sp"],
                                                    settings: PlaybackSettings(preferLibrary: true, personalize: true,
                                                                               ytMusic: true,
                                                                               library: .init(enabled: true))))
    }

    @Test func anOlderServersAnswersStillTurnItsLibraryOn() async {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let load = Task { await StreamPolicyLoader().load(using: api, into: h.controller) { PlaybackHarness.server } }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "reef.test", path: "/api/sources",
                             body: #"[{"key":"yt","name":"YouTube","default":true},{"key":"mc","name":"Monochrome"},{"key":"nd","name":"Library"}]"#))
        #expect(gate.succeed(host: "reef.test", path: "/api/settings",
                             body: #"{"values":{"prefer_library":true,"yt_personalize":false,"ytmusic":true},"schema":[]}"#))
        await load.value
        #expect(h.controller.policy?.settings.library == nil && h.controller.policy?.usesLibraryCopies == true)
        h.controller.play([Self.kept], startingAt: 0)
        #expect(path(h.engine.lastURL) == "/api/stream/nd%3Alib7")
    }

    @Test func malformedOrMissingSettingsLeaveThePolicyUnknown() async {
        for settings in [#"{"values":{},"schema":[]}"#, #"{"values":{"prefer_library":"yes","yt_personalize":false,"ytmusic":true}}"#, "{}",
                         #"{"values":{"prefer_library":true,"yt_personalize":false,"ytmusic":true},"library":{}}"#,
                         #"{"values":{"prefer_library":true,"yt_personalize":false,"ytmusic":true},"library":true}"#] {
            let gate = GatedTransport()
            let h = PlaybackHarness(transport: gate)
            h.controller.updatePolicy(TestPolicies.policy(), for: PlaybackHarness.server)
            let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
            let load = Task { await StreamPolicyLoader().load(using: api, into: h.controller) { PlaybackHarness.server } }
            #expect(await gate.waitForRequests(2))
            #expect(gate.succeed(host: "reef.test", path: "/api/sources", body: #"[{"key":"nd","name":"Library"}]"#))
            #expect(gate.succeed(host: "reef.test", path: "/api/settings", body: settings))
            await load.value
            #expect(h.controller.policy == nil, "\(settings)")
            h.controller.play([Self.kept], startingAt: 0)
            #expect(path(h.engine.lastURL) == "/api/stream/aaaaaaaaaa1")
        }
    }

    @Test func aPolicyForAServerLeftMeanwhileOrAnOlderLoadIsDropped() async {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        let api = ReefAPI(server: PlaybackHarness.server, transport: gate)
        let loader = StreamPolicyLoader()
        let current = CurrentServer(PlaybackHarness.server)
        let first = Task { await loader.load(using: api, into: h.controller) { current.value } }
        #expect(await gate.waitForRequests(2))
        let second = Task { await loader.load(using: api, into: h.controller) { current.value } }
        #expect(await gate.waitForRequests(4))
        // The newer load answers "no library", then the older one answers "library": the older one is dropped.
        #expect(gate.succeed(host: "reef.test", path: "/api/sources", body: #"[{"key":"yt","name":"YouTube"}]"#, newest: true))
        #expect(gate.succeed(host: "reef.test", path: "/api/settings",
                             body: #"{"values":{"prefer_library":true,"yt_personalize":false,"ytmusic":true}}"#, newest: true))
        await second.value
        #expect(gate.succeed(host: "reef.test", path: "/api/sources", body: #"[{"key":"nd","name":"Library"}]"#))
        #expect(gate.succeed(host: "reef.test", path: "/api/settings",
                             body: #"{"values":{"prefer_library":true,"yt_personalize":false,"ytmusic":true}}"#))
        await first.value
        #expect(h.controller.policy?.libraryEnabled == false)

        // Another server by the time the answer comes: nothing lands.
        h.controller.updatePolicy(nil, for: PlaybackHarness.server)
        let third = Task { await loader.load(using: api, into: h.controller) { current.value } }
        #expect(await gate.waitForRequests(2))
        current.value = ServerAddress("http://elsewhere.test")!
        #expect(gate.succeed(host: "reef.test", path: "/api/sources", body: #"[{"key":"nd","name":"Library"}]"#))
        #expect(gate.succeed(host: "reef.test", path: "/api/settings",
                             body: #"{"values":{"prefer_library":true,"yt_personalize":false,"ytmusic":true}}"#))
        await third.value
        #expect(h.controller.policy == nil)
    }

    // MARK: Placeholders

    @Test func aPlaceholderIsMatchedBeforeItStreamsAndReplacedInPlace() async throws {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        h.controller.play([Self.plain, Self.placeholder, Self.plain], startingAt: 1)
        let occurrence = h.controller.currentEntry?.id
        #expect(h.engine.loads.isEmpty)
        #expect(h.controller.status == .loading)
        #expect(await gate.waitForRequests(1))
        let request = try #require(gate.requests.first)
        #expect(request.url?.path() == "/api/match")
        #expect(request.httpMethod == "POST")
        let body = try #require(request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(body["title"] as? String == "Imported")
        #expect(body["artist"] as? String == "Band")
        #expect(body["duration"] as? Double == 201)
        #expect(body["key"] as? String == "band - imported")

        #expect(gate.succeed(host: "reef.test", path: "/api/match", body: Self.matchBody))
        #expect(await waitUntil { h.engine.loads.count == 1 })
        #expect(path(h.engine.lastURL) == "/api/stream/cccccccccc3")
        #expect(h.controller.currentEntry?.id == occurrence)
        #expect(h.controller.queueIDs == ["bbbbbbbbbb2", "cccccccccc3", "bbbbbbbbbb2"])
        #expect(!h.engine.loads.contains { $0.url.path().contains("pq") })
        h.engine.emit(.ready(duration: 200))
        #expect(h.engine.playCount == 1)
    }

    @Test func aPlaceholderNotFoundFailsWithWhatToDoAndIsNotSkipped() async {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        h.controller.play([Self.placeholder, Self.plain], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        #expect(gate.fail(host: "reef.test", path: "/api/match", status: 404))
        #expect(await waitUntil {
            if case .failed = h.controller.status { return true }
            return false
        })
        guard case .failed(let message) = h.controller.status else { return }
        #expect(message.contains("wasn't found"))
        #expect(h.controller.currentIndex == 0)
        #expect(!h.controller.wantsToPlay)
        #expect(h.engine.loads.isEmpty)
        // Next still works.
        h.controller.next()
        #expect(path(h.engine.lastURL) == "/api/stream/bbbbbbbbbb2")
    }

    @Test func aFailedLookupCanBeTriedAgainWithPlay() async {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        h.controller.play([Self.placeholder], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        #expect(gate.fail(host: "reef.test", path: "/api/match", status: 502))
        #expect(await waitUntil {
            if case .failed = h.controller.status { return true }
            return false
        })
        guard case .failed(let message) = h.controller.status else { return }
        #expect(message.contains("Couldn't look up"))
        h.controller.play()
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "reef.test", path: "/api/match", body: Self.matchBody))
        #expect(await waitUntil { h.engine.loads.count == 1 })
        #expect(gate.requests.count == 2)
    }

    @Test func aLateMatchAfterPauseAnotherSelectionOrAnotherServerIsDropped() async {
        let commands: [(String, (PlaybackHarness) -> Void)] = [
            ("pause", { $0.controller.pause() }),
            ("next", { $0.controller.next() }),
            ("new queue", { $0.controller.play([Self.plain], startingAt: 0) }),
            ("server", { $0.controller.serverDidChange(to: ReefAPI(server: ServerAddress("http://b.test")!,
                                                                   transport: FakeTransport())) }),
        ]
        for (name, command) in commands {
            let gate = GatedTransport()
            let h = PlaybackHarness(transport: gate)
            h.controller.play([Self.placeholder, Self.kept], startingAt: 0)
            #expect(await gate.waitForRequests(1), "\(name)")
            command(h)
            let loads = h.engine.loads.count
            #expect(gate.succeed(host: "reef.test", path: "/api/match", body: Self.matchBody), "\(name)")
            for _ in 0..<20 { await Task.yield() }
            #expect(h.engine.loads.count == loads, "\(name)")
            #expect(!h.controller.queueIDs.contains("cccccccccc3"), "\(name)")
        }
    }

    @Test func pausingDuringAMatchLooksItUpAgainOnPlay() async {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        h.controller.play([Self.placeholder], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.pause()
        #expect(h.controller.status == .paused)
        #expect(gate.succeed(host: "reef.test", path: "/api/match", body: Self.matchBody))
        for _ in 0..<20 { await Task.yield() }
        #expect(h.engine.loads.isEmpty)
        h.controller.play()
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "reef.test", path: "/api/match", body: Self.matchBody))
        #expect(await waitUntil { h.engine.loads.count == 1 })
    }

    @Test func aSeekWhileMatchingIsWhereTheSongStarts() async {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        h.controller.play([Self.placeholder], startingAt: 0)
        #expect(await gate.waitForRequests(1))
        h.controller.seek(to: 42)
        #expect(gate.succeed(host: "reef.test", path: "/api/match", body: Self.matchBody))
        #expect(await waitUntil { h.engine.loads.count == 1 })
        h.engine.emit(.ready(duration: 200))
        #expect(h.engine.seeks == [42])
    }

    @Test func aMatchWhileShuffledReplacesTheSameOccurrenceInTheSnapshot() async {
        let gate = GatedTransport()
        let h = PlaybackHarness(transport: gate)
        h.controller.play([Self.plain, Self.kept, Self.placeholder, Self.monochrome], startingAt: 0)
        h.engine.emit(.ready(duration: 100))
        h.controller.setShuffle(true)
        let occurrence = h.controller.entries.first { $0.track.isPlaceholder }!.id
        h.controller.select(occurrence)
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "reef.test", path: "/api/match", body: Self.matchBody))
        #expect(await waitUntil { h.engine.loads.count == 2 })
        h.controller.setShuffle(false)
        #expect(h.controller.queueIDs == ["bbbbbbbbbb2", "aaaaaaaaaa1", "cccccccccc3", "mc:9"])
        #expect(h.controller.currentEntry?.id == occurrence)
        #expect(h.controller.currentIndex == 2)
    }

    @Test func malformedMatchAnswersFail() throws {
        let decoder = JSONDecoder()
        #expect(throws: (any Error).self) {
            try decoder.decode(MatchResult.self, from: Data(#"{"score":1}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try decoder.decode(MatchResult.self, from: Data(#"{"track":{"id":"pq:0123abcd","title":"x"}}"#.utf8))
        }
        let result = try decoder.decode(MatchResult.self, from: Data(Self.matchBody.utf8))
        #expect(result.track.id == "cccccccccc3")
        #expect(result.key == "band - imported")
    }

    @Test func placeholdersDecodeTheirMatchKey() throws {
        let json = #"[{"id":"pq:0123abcd","q":true,"title":"T","artist":"A","channel":"A","key":"a - t"},{"id":"pq:0123abce","q":true,"title":"U","key":"bad/key"},{"id":"aaaaaaaaaa1","title":"V","key":"ignored"}]"#
        let tracks = try JSONDecoder().decode([Track].self, from: Data(json.utf8))
        #expect(tracks.map(\.matchKey) == ["a - t", nil, nil])
    }
}

/// The server the app is on, changed by the test while work is waiting.
@MainActor
final class CurrentServer {
    var value: ServerAddress

    init(_ value: ServerAddress) {
        self.value = value
    }
}
