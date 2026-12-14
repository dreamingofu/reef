import Foundation
import Testing
@testable import Reef

/// Per-server saved sessions: what is stored, atomic files, bad files, and the paused cold restore.
@MainActor
struct PlaybackSessionTests {
    private static let kept = Track(id: "aaaaaaaaaa1", title: "Kept", artist: "A", album: "Al", duration: 100,
                                    albumID: "MPREabcdefgh", artists: [ArtistCredit(name: "A", id: "UCabcdefghijklmnopqrstuv")],
                                    libraryID: "lib7", explicit: true)
    private static let placeholder = Track(id: "pq:0123abcd", title: "Imported", artist: "Band", duration: 201,
                                           matchKey: "band - imported")
    private static let other = Track(id: "sc:9", title: "Other", artist: "M", duration: 50)
    private static let serverB = ServerAddress("http://b.test")!

    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "reef-session-tests-\(UUID().uuidString)",
                                                         directoryHint: .isDirectory)
    }

    // MARK: Representation

    @Test func aSessionKeepsLibraryCopiesPlaceholderKeysModesAndOccurrences() throws {
        var random = PlaybackRandom(seed: 5)
        var queue = PlaybackQueue()
        queue.replace(with: [Self.kept, Self.placeholder, Self.kept, Self.other], startingAt: 2, using: &random)
        queue.setShuffle(true, using: &random)
        queue.repeatMode = .one
        let session = PlaybackSession(queue: queue, position: 12.5)
        let data = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(PlaybackSession.self, from: data)
        let (restored, position) = try #require(decoded.restored())
        #expect(restored == queue)
        #expect(position == 12.5)
        #expect(restored.entries[2].track.libraryID == "lib7")
        #expect(restored.entries.first { $0.track.isPlaceholder }?.track.matchKey == "band - imported")
        #expect(restored.entries.map(\.track) == queue.entries.map(\.track))
        // Track.encode (a mutation body) would have dropped both: the session has its own shape.
        let body = try #require(String(data: JSONEncoder().encode(Self.kept), encoding: .utf8))
        #expect(!body.contains("lib7"))
    }

    @Test func badSessionsAreNotRestored() throws {
        var random = PlaybackRandom(seed: 1)
        var queue = PlaybackQueue()
        queue.replace(with: [Self.kept, Self.other], startingAt: 1, using: &random)
        let good = PlaybackSession(queue: queue, position: 10)

        var version = good
        version.version = 99
        #expect(version.restored() == nil)

        var missingCurrent = good
        missingCurrent.current = UUID()
        #expect(missingCurrent.restored() == nil)

        var empty = good
        empty.entries = []
        #expect(empty.restored() == nil)

        var duplicates = good
        duplicates.entries.append(duplicates.entries[0])
        #expect(duplicates.restored() == nil)

        var duplicateSnapshot = good
        duplicateSnapshot.original = [good.entries[0].id, good.entries[0].id, good.entries[1].id]
        #expect(duplicateSnapshot.restored() == nil)

        let badTrack = try JSONDecoder().decode(PlaybackSession.self, from: Data(
            String(decoding: JSONEncoder().encode(good), as: UTF8.self)
                .replacingOccurrences(of: "\"sc:9\"", with: "\"sc:bad id\"").utf8))
        #expect(badTrack.restored() == nil)

        // A position that isn't finite starts at 0; one past the end is clamped to the track.
        var infinite = good
        infinite.position = .infinity
        #expect(infinite.restored()?.position == 0)
        var nan = good
        nan.position = .nan
        #expect(nan.restored()?.position == 0)
        var late = good
        late.position = 900
        #expect(late.restored()?.position == 50)
        #expect(PlaybackSession(queue: queue, position: -.infinity).position == 0)
    }

    @Test func theFileStoreWritesOneAtomicFilePerServerAndSurvivesCorruption() throws {
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileSessionStore(directory: directory)
        var random = PlaybackRandom(seed: 1)
        var queue = PlaybackQueue()
        queue.replace(with: [Self.kept], startingAt: 0, using: &random)
        let session = PlaybackSession(queue: queue, position: 3)

        store.save(session, for: PlaybackHarness.server)
        #expect(store.load(for: PlaybackHarness.server) == session)
        #expect(store.load(for: Self.serverB) == nil)
        #expect(store.fileURL(for: PlaybackHarness.server) != store.fileURL(for: Self.serverB))
        // No temporary file is left behind by the atomic write.
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path())
        #expect(files == [store.fileURL(for: PlaybackHarness.server).lastPathComponent])

        try Data("{not json".utf8).write(to: store.fileURL(for: Self.serverB))
        #expect(store.load(for: Self.serverB) == nil)
        try Data(#"{"version":1}"#.utf8).write(to: store.fileURL(for: Self.serverB))
        #expect(store.load(for: Self.serverB) == nil)

        store.save(nil, for: PlaybackHarness.server)
        #expect(store.load(for: PlaybackHarness.server) == nil)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL(for: PlaybackHarness.server).path()))
    }

    // MARK: Controller

    private func savedSession(_ tracks: [Track], at index: Int, position: Double, shuffled: Bool = false,
                              repeatMode: RepeatMode = .off) -> PlaybackSession {
        var random = PlaybackRandom(seed: 2)
        var queue = PlaybackQueue()
        queue.replace(with: tracks, startingAt: index, using: &random)
        queue.setShuffle(shuffled, using: &random)
        queue.repeatMode = repeatMode
        return PlaybackSession(queue: queue, position: position)
    }

    @Test func coldLaunchRestoresPausedWithoutLoadingOrActivatingAudio() {
        let store = MemorySessionStore()
        store.sessions[PlaybackHarness.server] = savedSession([Self.kept, Self.other], at: 1, position: 33,
                                                              shuffled: true, repeatMode: .all)
        let h = PlaybackHarness(store: store)
        h.controller.restoreSession()
        #expect(h.controller.currentTrack?.id == "sc:9")
        #expect(h.controller.status == .paused)
        #expect(!h.controller.wantsToPlay)
        #expect(h.controller.elapsed == 33)
        #expect(h.controller.isShuffled)
        #expect(h.controller.repeatMode == .all)
        #expect(h.engine.loads.isEmpty)
        #expect(h.session.activations == 0)
        #expect(h.nowPlaying.latest?.rate == 0)

        // Play loads it and resumes where it was once ready.
        h.controller.play()
        #expect(h.engine.loads.count == 1)
        #expect(h.engine.lastURL?.query()?.contains("fresh=") != true)  // no fresh token (a kept-copy query may be there)
        #expect(h.engine.seeks.isEmpty)
        h.engine.emit(.ready(duration: 50))
        #expect(h.engine.seeks == [33])
        #expect(h.engine.playCount == 1)
    }

    @Test func aRestoredPlaceholderIsNotMatchedUntilPlay() async {
        let gate = GatedTransport()
        let store = MemorySessionStore()
        store.sessions[PlaybackHarness.server] = savedSession([Self.placeholder, Self.kept], at: 0, position: 0)
        let h = PlaybackHarness(transport: gate, store: store)
        h.controller.restoreSession()
        for _ in 0..<10 { await Task.yield() }
        #expect(gate.requests.isEmpty)
        #expect(h.controller.currentTrack?.isPlaceholder == true)
        h.controller.play()
        #expect(await gate.waitForRequests(1))
        #expect(gate.requests.first?.url?.path() == "/api/match")
        #expect(gate.succeed(host: "reef.test", path: "/api/match",
                             body: #"{"track":{"id":"cccccccccc3","title":"Imported"},"key":"k"}"#))
        #expect(await waitUntil { h.engine.loads.count == 1 })
        // The match is saved in the session, in the same occurrence.
        let saved = store.sessions[PlaybackHarness.server]?.restored()?.queue
        #expect(saved?.entries.map(\.track.id) == ["cccccccccc3", "aaaaaaaaaa1"])
    }

    @Test func editsModesPausesAndSeeksAreSavedProgressOnlyAtACadence() {
        let store = MemorySessionStore()
        let h = PlaybackHarness(store: store)
        h.startPlaying(at: 0)
        #expect(store.sessions[PlaybackHarness.server]?.restored()?.queue.entries.count == 3)

        let writes = store.saves.count
        // Progress every half second for 10 s: no write yet (the cadence is 15 s).
        h.listen(from: 0, for: 10)
        #expect(store.saves.count == writes)
        h.listen(from: 10, for: 6)
        #expect(store.saves.count == writes + 1)
        #expect(store.sessions[PlaybackHarness.server]?.position ?? 0 >= 15)

        h.controller.setRepeatMode(.one)
        #expect(store.sessions[PlaybackHarness.server]?.repeatMode == .one)
        h.controller.seek(to: 40)
        #expect(store.sessions[PlaybackHarness.server]?.position == 40)
        h.controller.pause()
        h.controller.appDidEnterBackground()
        #expect(store.sessions[PlaybackHarness.server]?.position == 40)
        h.controller.remove(h.controller.entries[1].id)
        #expect(store.sessions[PlaybackHarness.server]?.entries.count == 2)

        h.controller.stop()
        #expect(store.sessions[PlaybackHarness.server] == nil)
    }

    @Test func aServerChangeSavesTheOldSessionAndRestoresTheNewOnePaused() {
        let store = MemorySessionStore()
        store.sessions[Self.serverB] = savedSession([Self.other], at: 0, position: 7)
        let h = PlaybackHarness(store: store)
        h.startPlaying(at: 1)
        h.listen(from: 0, for: 5)

        h.controller.serverDidChange(to: ReefAPI(server: Self.serverB, transport: FakeTransport()))
        // A's session holds where it was; B comes back paused, with only B's rows published.
        let saved = store.sessions[PlaybackHarness.server]
        #expect(saved?.position == 5)
        #expect(saved?.restored()?.queue.current?.track.id == "nd:two")
        #expect(h.controller.queueIDs == ["sc:9"])
        #expect(h.controller.status == .paused)
        #expect(!h.controller.wantsToPlay)
        #expect(h.controller.elapsed == 7)
        #expect(h.engine.loads.count == 1)
        let afterSwitch = h.nowPlaying.snapshots.drop { $0 != nil }.drop { $0 == nil }
        #expect(afterSwitch.allSatisfy { $0?.title == "Other" })

        // Back to A: its own queue, paused, where it was.
        h.controller.serverDidChange(to: ReefAPI(server: PlaybackHarness.server, transport: FakeTransport()))
        #expect(h.controller.currentTrack?.id == "nd:two")
        #expect(h.controller.elapsed == 5)
        #expect(store.sessions[Self.serverB]?.position == 7)
    }

    @Test func aRestoreNeverReplacesAQueueAlreadyPlaying() {
        let store = MemorySessionStore()
        store.sessions[PlaybackHarness.server] = savedSession([Self.other], at: 0, position: 7)
        let h = PlaybackHarness(store: store)
        h.startPlaying(at: 0)
        h.controller.restoreSession()
        #expect(h.controller.queueIDs == PlaybackHarness.tracks.map(\.id))
        #expect(h.controller.status == .playing)
    }
}
