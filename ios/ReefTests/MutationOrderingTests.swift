import Foundation
import Testing
import UIKit
@testable import Reef

/// A confirmed write is newer than any read still on its way; a server change (even back to the same server)
/// starts over; a late answer never overrides what the listener did since.
@MainActor
struct MutationOrderingTests {
    private let gate = GatedTransport()
    private let a = ServerAddress("https://a.test")!
    private let b = ServerAddress("https://b.test")!

    private func api(_ server: ServerAddress) -> ReefAPI {
        ReefAPI(server: server, transport: gate)
    }

    private static let playlistID = "abcdef12"
    private static let otherID = "bcdefa23"
    private static let path = "/api/playlists/abcdef12"
    private static let oldList = #"[{"id":"abcdef12","name":"old","count":2}]"#
    private static let oldDetail =
        #"{"id":"abcdef12","name":"old","tracks":[{"id":"abcdefghijk"},{"id":"bcdefghijkl"}]}"#
    private static let track = Track(id: "abcdefghijk", title: "track", artist: "artist")

    private static func detail(_ name: String, id: String = playlistID) -> String {
        #"{"id":"\#(id)","name":"\#(name)","tracks":[]}"#
    }

    private func names(_ store: PlaylistStore, on server: ServerAddress) -> [String]? {
        store.summaries(on: server).value?.map(\.name)
    }

    private func loadedStore() async -> PlaylistStore {
        let store = PlaylistStore()
        let load = Task { await store.loadList(using: api(a)) }
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "a.test", path: "/api/playlists", body: Self.oldList))
        await load.value
        return store
    }

    private func loadedDetail(_ store: PlaylistStore) async {
        let load = Task { await store.loadDetail(Self.playlistID, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.oldDetail))
        await load.value
    }

    // MARK: - Playlists

    @Test func aListReadStartedDuringARenameDoesNotUndoIt() async {
        let store = await loadedStore()
        let rename = Task { await store.rename(Self.playlistID, to: "new", using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let refresh = Task { await store.loadList(using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.detail("new")))
        await rename.value
        #expect(names(store, on: a) == ["new"])
        // The refresh's snapshot predates the rename.
        #expect(gate.succeed(host: "a.test", path: "/api/playlists", body: Self.oldList))
        await refresh.value
        #expect(names(store, on: a) == ["new"])
    }

    @Test func aListReadStartedDuringADeleteDoesNotBringItBack() async {
        let store = await loadedStore()
        let delete = Task { await store.delete(Self.playlistID, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let refresh = Task { await store.loadList(using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: Self.path, body: ""))
        #expect(await delete.value)
        #expect(gate.succeed(host: "a.test", path: "/api/playlists",
                             body: #"[{"id":"abcdef12","name":"old","count":2},{"id":"bcdefa23","name":"b","count":0}]"#))
        await refresh.value
        // The server's other rows still come through.
        #expect(names(store, on: a) == ["b"])
    }

    @Test func aFirstListLoadOverlappingACreateEndsWithTheServersRowsAndTheNewOne() async {
        let store = PlaylistStore()
        let load = Task { await store.loadList(using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let create = Task { await store.create(named: "made", using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: "/api/playlists",
                             body: Self.detail("made", id: Self.otherID), newest: true))
        #expect(await create.value?.id == Self.otherID)
        #expect(store.summaries(on: a) == .loading)
        #expect(gate.succeed(host: "a.test", path: "/api/playlists", body: Self.oldList))
        await load.value
        #expect(names(store, on: a) == ["made", "old"])
        #expect(!store.isCreating)
    }

    @Test func aFirstListLoadOverlappingARenameStillEnds() async {
        let store = PlaylistStore()
        let load = Task { await store.loadList(using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let rename = Task { await store.rename(Self.playlistID, to: "new", using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.detail("new")))
        await rename.value
        #expect(gate.succeed(host: "a.test", path: "/api/playlists", body: Self.oldList))
        await load.value
        #expect(names(store, on: a) == ["new"])
    }

    @Test func aDetailReadStartedDuringAWriteDoesNotReplaceItsAnswer() async {
        let store = await loadedStore()
        await loadedDetail(store)
        let rename = Task { await store.rename(Self.playlistID, to: "new", using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let read = Task { await store.loadDetail(Self.playlistID, using: api(a)) }
        #expect(await gate.waitForRequests(2))
        // The PATCH (oldest) confirms first, then the read started after it was sent.
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.detail("new")))
        await rename.value
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.oldDetail))
        await read.value
        #expect(store.detail(Self.playlistID, on: a).value?.name == "new")
    }

    @Test func anAnswerForAnotherPlaylistChangesNeitherPlaylist() async {
        let store = PlaylistStore()
        let load = Task { await store.loadList(using: api(a)) }
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "a.test", path: "/api/playlists", body:
            #"[{"id":"abcdef12","name":"old","count":2},{"id":"bcdefa23","name":"b","count":0}]"#))
        await load.value
        let rename = Task { await store.rename(Self.playlistID, to: "new", using: api(a)) }
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.detail("hijacked", id: Self.otherID)))
        // Nothing of it is shown; the server is asked what it has instead (list and playlist), not sent again.
        #expect(await gate.waitForRequests(2))
        #expect(names(store, on: a) == ["old", "b"])
        #expect(store.detail(Self.otherID, on: a) == .loading)
        #expect(store.message?.contains("another playlist") == true)
        #expect(gate.succeed(host: "a.test", path: "/api/playlists", body:
            #"[{"id":"abcdef12","name":"old","count":2},{"id":"bcdefa23","name":"b","count":0}]"#))
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.oldDetail))
        await rename.value
        #expect(names(store, on: a) == ["old", "b"])
        #expect(store.detail(Self.playlistID, on: a).value?.name == "old")
        #expect(gate.pendingCount == 0)
    }

    @Test func aDetailReadAnsweredWithAnotherPlaylistFails() async {
        let store = PlaylistStore()
        let read = Task { await store.loadDetail(Self.playlistID, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.detail("b", id: Self.otherID)))
        await read.value
        guard case .failed = store.detail(Self.playlistID, on: a) else {
            Issue.record("not failed")
            return
        }
        #expect(store.detail(Self.otherID, on: a) == .loading)
    }

    @Test func aMoveAnsweredAfterTheServerChangedSaysNothingOnTheNewOne() async {
        let store = await loadedStore()
        await loadedDetail(store)
        let move = Task { await store.move(from: 0, to: 1, in: Self.playlistID, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        store.serverDidChange()
        let loadB = Task { await store.loadList(using: api(b)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "b.test", path: "/api/playlists", body: "[]"))
        await loadB.value
        // A's answer is in another order than expected: on A it would say so.
        #expect(gate.succeed(host: "a.test", path: "/api/playlists/abcdef12/move", body: Self.oldDetail))
        await move.value
        #expect(store.message == nil)
        #expect(store.summaries(on: b) == .loaded([]))
        #expect(gate.pendingCount == 0)
    }

    @Test func aMoveAnsweredAfterLeavingAndComingBackIsDropped() async {
        let store = await loadedStore()
        await loadedDetail(store)
        let move = Task { await store.move(from: 0, to: 1, in: Self.playlistID, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        store.serverDidChange()
        // Back on A (same address): a fresh detail and a new write of the same playlist.
        let reload = Task { await store.loadDetail(Self.playlistID, using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.oldDetail))
        await reload.value
        let rename = Task { await store.rename(Self.playlistID, to: "new", using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(store.busy.contains(Self.playlistID))
        #expect(gate.succeed(host: "a.test", path: "/api/playlists/abcdef12/move", body: Self.oldDetail))
        await move.value
        // The old answer neither speaks, nor publishes, nor ends the new write.
        #expect(store.message == nil)
        #expect(store.busy.contains(Self.playlistID))
        #expect(store.detail(Self.playlistID, on: a).value?.tracks.map(\.id) == ["abcdefghijk", "bcdefghijkl"])
        #expect(gate.succeed(host: "a.test", path: Self.path, body: Self.detail("new")))
        await rename.value
        #expect(store.busy.isEmpty)
        #expect(store.detail(Self.playlistID, on: a).value?.name == "new")
    }

    @Test func aCreateAnsweredAfterLeavingAndComingBackDoesNotEndTheNewOne() async {
        let store = PlaylistStore()
        let first = Task { await store.create(named: "first", using: api(a)) }
        #expect(await gate.waitForRequests(1))
        store.serverDidChange()
        let second = Task { await store.create(named: "second", using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: "/api/playlists", body: Self.detail("first", id: Self.otherID)))
        #expect(await first.value == nil)
        #expect(store.isCreating)
        #expect(gate.succeed(host: "a.test", path: "/api/playlists", body: Self.detail("second")))
        #expect(await second.value?.name == "second")
        #expect(!store.isCreating)
        #expect(store.detail(Self.otherID, on: a) == .loading)
    }

    // MARK: - Likes

    private func loadedLibrary(liked: String = "[]") async -> LibraryModel {
        let library = LibraryModel()
        let load = Task { await library.load(using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: "/api/history", body: "[]"))
        #expect(gate.succeed(host: "a.test", path: "/api/likes", body: liked))
        await load.value
        return library
    }

    private static let likePath = "/api/likes/abcdefghijk"
    private static let likeEntry = #"{"entry":{"id":"abcdefghijk","title":"track"}}"#

    @Test func aLikedReadStartedDuringALikeDoesNotUndoIt() async {
        let library = await loadedLibrary()
        let like = Task { await library.setLiked(true, Self.track, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let refresh = Task { await library.load(using: api(a)) }
        #expect(await gate.waitForRequests(3))
        #expect(gate.succeed(host: "a.test", path: Self.likePath, body: Self.likeEntry))
        await like.value
        #expect(library.isLiked(Self.track, on: a))
        #expect(gate.succeed(host: "a.test", path: "/api/history", body: "[]"))
        #expect(gate.succeed(host: "a.test", path: "/api/likes", body: "[]"))
        await refresh.value
        #expect(library.isLiked(Self.track, on: a))
        #expect(library.liked(on: a).value?.map(\.id) == ["abcdefghijk"])
    }

    @Test func aLikedReadStartedDuringAnUnlikeDoesNotUndoIt() async {
        let library = await loadedLibrary(liked: #"[{"id":"abcdefghijk"},{"id":"bcdefghijkl"}]"#)
        let unlike = Task { await library.setLiked(false, Self.track, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let refresh = Task { await library.load(using: api(a)) }
        #expect(await gate.waitForRequests(3))
        #expect(gate.succeed(host: "a.test", path: Self.likePath, body: ""))
        await unlike.value
        #expect(gate.succeed(host: "a.test", path: "/api/history", body: "[]"))
        #expect(gate.succeed(host: "a.test", path: "/api/likes", body: #"[{"id":"abcdefghijk"},{"id":"bcdefghijkl"}]"#))
        await refresh.value
        #expect(!library.isLiked(Self.track, on: a))
        #expect(library.liked(on: a).value?.map(\.id) == ["bcdefghijkl"])
    }

    @Test func aFirstLoadOverlappingALikeEndsLoadedWithIt() async {
        let library = LibraryModel()
        let load = Task { await library.load(using: api(a)) }
        #expect(await gate.waitForRequests(2))
        let like = Task { await library.setLiked(true, Self.track, using: api(a)) }
        #expect(await gate.waitForRequests(3))
        #expect(gate.succeed(host: "a.test", path: Self.likePath, body: Self.likeEntry))
        await like.value
        #expect(library.isLiked(Self.track, on: a))
        #expect(gate.succeed(host: "a.test", path: "/api/history", body: "[]"))
        #expect(gate.succeed(host: "a.test", path: "/api/likes", body: #"[{"id":"bcdefghijkl"}]"#))
        await load.value
        #expect(library.liked(on: a).value?.map(\.id) == ["abcdefghijk", "bcdefghijkl"])
        #expect(library.kept(on: a) == .loaded([]))
    }

    @Test func aLikeAnsweredAfterLeavingAndComingBackIsDropped() async {
        let library = await loadedLibrary()
        let old = Task { await library.setLiked(true, Self.track, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        library.serverDidChange()
        // Back on A: a fresh list, then an unlike of the same track.
        let reload = Task { await library.load(using: api(a)) }
        #expect(await gate.waitForRequests(3))
        #expect(gate.succeed(host: "a.test", path: "/api/history", body: "[]"))
        #expect(gate.succeed(host: "a.test", path: "/api/likes", body: "[]"))
        await reload.value
        let unlike = Task { await library.setLiked(false, Self.track, using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(library.pendingLikes.contains(Self.track.id))
        #expect(gate.succeed(host: "a.test", path: Self.likePath, body: Self.likeEntry))
        await old.value
        // The old like neither shows nor ends the pending unlike.
        #expect(!library.isLiked(Self.track, on: a))
        #expect(library.pendingLikes.contains(Self.track.id))
        #expect(gate.succeed(host: "a.test", path: Self.likePath, body: ""))
        await unlike.value
        #expect(library.pendingLikes.isEmpty)
        #expect(library.liked(on: a) == .loaded([]))
    }

    @Test func aKeepFinishedAfterTheServerChangedDoesNotReloadTheOldServer() async {
        let defaults = UserDefaults(suiteName: "reef-tests-\(UUID().uuidString)")!
        let settings = ServerSettings(defaults: defaults, transport: gate)
        settings.update(to: a)
        let library = LibraryModel()
        let handler = AppDependencies.keepFinishedHandler(library: library, settings: settings)
        handler(api(a))
        // The reload is queued; the server changes before it runs.
        settings.update(to: b)
        library.serverDidChange()
        for _ in 0..<50 { await Task.yield() }
        #expect(gate.pendingCount == 0)
        #expect(library.kept(on: a) == .loading)
        #expect(library.kept(on: b) == .loading)

        // On the current server it does reload.
        handler(api(b))
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "b.test", path: "/api/history", body: #"[{"id":"abcdefghijk"}]"#))
        for _ in 0..<50 where library.kept(on: b) == .idle { await Task.yield() }
        #expect(library.kept(on: b).value?.map(\.id) == ["abcdefghijk"])
    }

    // MARK: - Keeps

    private static func job(_ status: String, percent: Int = 0) -> String {
        #"{"id":"job1","video_id":"abcdefghijk","title":"track","status":"\#(status)","percent":\#(percent)}"#
    }

    @Test func anOlderJobsSnapshotDoesNotEraseAConfirmedKeep() async {
        let jobs = KeepJobsModel(sleeper: ManualSleeper())
        let refresh = Task { await jobs.refresh(using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let keep = Task { await jobs.keep(Self.track, using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: "/api/download", body: Self.job("queued")))
        await keep.value
        #expect(jobs.visibleJobs(on: a).count == 1)
        #expect(gate.succeed(host: "a.test", path: "/api/jobs", body: "[]"))
        await refresh.value
        #expect(jobs.visibleJobs(on: a).map(\.id) == ["job1"])
        #expect(jobs.isPolling)
        jobs.serverDidChange()
    }

    @Test func anOlderJobsAnswerDoesNotReplaceANewerOne() async {
        let jobs = KeepJobsModel(sleeper: ManualSleeper())
        let first = Task { await jobs.refresh(using: api(a)) }
        #expect(await gate.waitForRequests(1))
        let second = Task { await jobs.refresh(using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: "/api/jobs", body: "[\(Self.job("downloading", percent: 50))]",
                             newest: true))
        await second.value
        #expect(gate.succeed(host: "a.test", path: "/api/jobs", body: "[\(Self.job("queued"))]"))
        await first.value
        #expect(jobs.job(for: "abcdefghijk", on: a)?.status == .downloading)
        #expect(jobs.job(for: "abcdefghijk", on: a)?.percent == 50)
        jobs.serverDidChange()
    }

    @Test func aKeepAnsweredAfterLeavingAndComingBackIsDropped() async {
        let jobs = KeepJobsModel(sleeper: ManualSleeper())
        let old = Task { await jobs.keep(Self.track, using: api(a)) }
        #expect(await gate.waitForRequests(1))
        jobs.serverDidChange()
        let again = Task { await jobs.keep(Self.track, using: api(a)) }
        #expect(await gate.waitForRequests(2))
        #expect(gate.succeed(host: "a.test", path: "/api/download", body: Self.job("queued")))
        await old.value
        #expect(jobs.visibleJobs(on: a).isEmpty)
        #expect(jobs.pending.contains(Self.track.id))
        #expect(!jobs.isPolling)
        #expect(gate.succeed(host: "a.test", path: "/api/download",
                             body: #"{"id":"job2","video_id":"abcdefghijk","title":"track","status":"queued"}"#))
        await again.value
        #expect(jobs.pending.isEmpty)
        #expect(jobs.visibleJobs(on: a).map(\.id) == ["job2"])
        jobs.serverDidChange()
    }

    // MARK: - Mix radio

    private static let mix: MixSeed = try! JSONDecoder().decode(
        MixSeed.self, from: Data(#"{"name":"Seed","seed":{"id":"abcdefghijk","title":"seed"}}"#.utf8))
    private static let radio = #"[{"id":"cdefghijklm","title":"r1"},{"id":"defghijklmn","title":"r2"}]"#

    private func homeOnA() async -> HomeModel {
        let home = HomeModel()
        let load = Task { await home.load(using: api(a)) }
        #expect(await gate.waitForRequests(1))
        #expect(gate.succeed(host: "a.test", path: "/api/home", body: #"{"shelves":[]}"#))
        await load.value
        return home
    }

    /// Taps the mix, lets `meanwhile` happen while its radio loads, then answers it.
    private func startMix(_ home: HomeModel, _ playback: PlaybackController, current: ServerAddress? = nil,
                          meanwhile: () -> Void) async {
        let revision = playback.commandRevision
        let start = Task {
            await home.startMix(Self.mix, using: api(a), playback: playback, revision: revision) { current ?? a }
        }
        #expect(await gate.waitForRequests(1))
        meanwhile()
        #expect(gate.succeed(host: "a.test", path: "/api/radio/abcdefghijk", body: Self.radio))
        await start.value
    }

    @Test func aMixWithNothingInBetweenPlaysItsRadio() async {
        let home = await homeOnA()
        let harness = PlaybackHarness()
        await startMix(home, harness.controller) {}
        #expect(harness.controller.queue.map(\.id) == ["cdefghijklm", "defghijklmn"])
    }

    @Test func aLateMixDoesNotOverrideANewerSongPauseSkipSeekStopEditOrMode() async {
        let commands: [(String, (PlaybackController) -> Void)] = [
            ("song", { $0.play(PlaybackHarness.tracks, startingAt: 1) }),
            ("pause", { $0.pause() }),
            ("play", { $0.play() }),
            ("next", { $0.next() }),
            ("previous", { $0.previous() }),
            ("seek", { $0.seek(to: 5) }),
            ("stop", { $0.stop() }),
            // Queue edits and modes are listener commands too.
            ("select", { $0.select($0.entries[1].id) }),
            ("remove", { $0.remove($0.entries[2].id) }),
            ("move", { $0.moveUpcoming(fromOffsets: [1], toOffset: 0) }),
            ("play next", { $0.playNext([PlaybackHarness.tracks[2]]) }),
            ("add to queue", { $0.addToQueue([PlaybackHarness.tracks[2]]) }),
            ("shuffle", { $0.setShuffle(true) }),
            ("repeat", { $0.cycleRepeatMode() }),
        ]
        for (name, command) in commands {
            let home = await homeOnA()
            let harness = PlaybackHarness()
            harness.startPlaying(at: 0)
            await startMix(home, harness.controller) { command(harness.controller) }
            #expect(!harness.controller.queue.contains { $0.id == "cdefghijklm" }, "\(name)")
        }
    }

    @Test func aLateMixDoesNotOverrideTheSameSongPickedAgain() async {
        let home = await homeOnA()
        let harness = PlaybackHarness()
        harness.startPlaying(at: 0)
        await startMix(home, harness.controller) {
            harness.controller.play(PlaybackHarness.tracks, startingAt: 0)
        }
        #expect(harness.controller.queue == PlaybackHarness.tracks)
        #expect(harness.controller.currentIndex == 0)
    }

    @Test func aLateMixDoesNotPlayAfterTheServerChanged() async {
        let home = await homeOnA()
        let harness = PlaybackHarness()
        await startMix(home, harness.controller, current: b) {}
        #expect(harness.controller.queue.isEmpty)
    }

    @Test func aLateMixDoesNotRestartAfterTheOutputDeviceWentAway() async {
        let home = await homeOnA()
        let harness = PlaybackHarness()
        harness.startPlaying(at: 0)
        await startMix(home, harness.controller) { harness.controller.outputDeviceBecameUnavailable() }
        #expect(harness.controller.queue == PlaybackHarness.tracks)
        #expect(!harness.controller.wantsToPlay)
        #expect(harness.controller.status == .paused)
    }

    @Test func aFailedMixNobodyWantsAnyMoreSaysNothing() async {
        let home = await homeOnA()
        let harness = PlaybackHarness()
        let revision = harness.controller.commandRevision
        let start = Task {
            await home.startMix(Self.mix, using: api(a), playback: harness.controller, revision: revision) { a }
        }
        #expect(await gate.waitForRequests(1))
        harness.controller.play(PlaybackHarness.tracks, startingAt: 0)
        #expect(gate.fail(host: "a.test", path: "/api/radio/abcdefghijk", status: 502))
        await start.value
        #expect(home.message == nil)

        // Still wanted: the failure is reported.
        let wanted = Task {
            await home.startMix(Self.mix, using: api(a), playback: harness.controller,
                                revision: harness.controller.commandRevision) { a }
        }
        #expect(await gate.waitForRequests(1))
        #expect(gate.fail(host: "a.test", path: "/api/radio/abcdefghijk", status: 502))
        await wanted.value
        #expect(home.message?.contains("Couldn't start the Seed mix") == true)
    }

    @Test func interruptionsDoNotCountAsListenerCommands() {
        let harness = PlaybackHarness()
        harness.startPlaying(at: 0)
        let revision = harness.controller.commandRevision
        harness.controller.interruptionBegan()
        harness.controller.interruptionEnded(shouldResume: true)
        #expect(harness.controller.commandRevision == revision)
        #expect(harness.controller.wantsToPlay)
        harness.controller.outputDeviceBecameUnavailable()
        #expect(harness.controller.commandRevision > revision)
    }

    // MARK: - Artwork

    private static func png(side: Int) -> String {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        // GatedTransport answers with text; Latin-1 maps every byte to one character, so it round-trips.
        return String(data: data, encoding: .isoLatin1)!
    }

    private static let urlA = URL(string: "https://a.test/art/a.png")!
    private static let urlB = URL(string: "https://a.test/art/b.png")!

    @Test func anOldArtworkAnswerDoesNotLandAfterTheURLChanged() async {
        let loader = ArtworkLoader(transport: LatinTransport(gate: gate))
        let slot = ArtworkSlot()
        let showA = Task { await slot.show(Self.urlA, using: loader) }
        #expect(await gate.waitForRequests(1))
        let showB = Task { await slot.show(Self.urlB, using: loader) }
        #expect(await gate.waitForRequests(2))
        showA.cancel()
        #expect(gate.succeed(host: "a.test", path: "/art/a.png", body: Self.png(side: 1)))
        await showA.value
        #expect(slot.image == nil)
        #expect(gate.succeed(host: "a.test", path: "/art/b.png", body: Self.png(side: 2)))
        await showB.value
        #expect(slot.image?.size == CGSize(width: 2, height: 2))
    }

    @Test func anArtworkShownAgainTakesOnlyItsLatestRequest() async {
        let loader = ArtworkLoader(transport: LatinTransport(gate: gate))
        let slot = ArtworkSlot()
        // A, then B, then A again while the first A is still loading (the loader shares one request for A).
        let firstA = Task { await slot.show(Self.urlA, using: loader) }
        #expect(await gate.waitForRequests(1))
        let showB = Task { await slot.show(Self.urlB, using: loader) }
        #expect(await gate.waitForRequests(2))
        firstA.cancel()
        let secondA = Task { await slot.show(Self.urlA, using: loader) }
        for _ in 0..<20 { await Task.yield() }
        showB.cancel()
        #expect(gate.pendingCount == 2)
        #expect(gate.succeed(host: "a.test", path: "/art/b.png", body: Self.png(side: 2)))
        await showB.value
        #expect(slot.image == nil)
        #expect(gate.succeed(host: "a.test", path: "/art/a.png", body: Self.png(side: 1)))
        await firstA.value
        await secondA.value
        #expect(slot.image?.size == CGSize(width: 1, height: 1))
    }
}

/// Re-encodes the gate's text answers as Latin-1 bytes, so a test can answer with binary data (an image).
private final class LatinTransport: HTTPTransport {
    let gate: GatedTransport

    init(gate: GatedTransport) {
        self.gate = gate
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await gate.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        return (text.data(using: .isoLatin1) ?? data, response)
    }
}
