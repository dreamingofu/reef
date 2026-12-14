import Foundation
import Testing
@testable import Reef

/// The editable queue: occurrences (the same song twice), remove / move / play next / add, shuffle and repeat.
@MainActor
struct QueueTests {
    private static let a = Track(id: "aaaaaaaaaa1", title: "A", artist: "X", duration: 100)
    private static let b = Track(id: "nd:b", title: "B", artist: "X", duration: 100)
    private static let c = Track(id: "sc:c", title: "C", artist: "X", duration: 100)
    private static let d = Track(id: "sc:d", title: "D", artist: "X", duration: 100)
    private static let e = Track(id: "sc:e", title: "E", artist: "X", duration: 100)

    private func playing(_ tracks: [Track], at index: Int = 0, seed: UInt64 = 7) -> PlaybackHarness {
        let h = PlaybackHarness(seed: seed)
        h.controller.play(tracks, startingAt: index)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.playing)
        return h
    }

    // MARK: Occurrences

    @Test func theSameSongQueuedTwiceIsTwoRowsAndSelectionStaysOnTheOccurrence() {
        let h = playing([Self.a, Self.b, Self.a, Self.c], at: 2)
        let entries = h.controller.entries
        #expect(Set(entries.map(\.id)).count == 4)
        #expect(h.controller.currentEntry?.id == entries[2].id)

        // Removing the other copy of the same song keeps this one current.
        h.controller.remove(entries[0].id)
        #expect(h.controller.currentEntry?.id == entries[2].id)
        #expect(h.controller.currentIndex == 1)
        #expect(h.controller.queueIDs == ["nd:b", "aaaaaaaaaa1", "sc:c"])
        #expect(h.engine.loads.count == 1)

        // Moving rows around it keeps it too.
        h.controller.playNext([Self.d])
        h.controller.moveUpcoming(fromOffsets: [0], toOffset: 2)
        #expect(h.controller.currentEntry?.id == entries[2].id)
        #expect(h.controller.queueIDs == ["nd:b", "aaaaaaaaaa1", "sc:c", "sc:d"])
        #expect(h.engine.loads.count == 1)
    }

    @Test func selectingARowPlaysThatOccurrence() {
        let h = playing([Self.a, Self.b, Self.a])
        let second = h.controller.entries[2].id
        h.controller.pause()
        h.controller.select(second)
        #expect(h.controller.currentEntry?.id == second)
        #expect(h.controller.currentIndex == 2)
        #expect(h.controller.wantsToPlay)
        #expect(h.engine.loads.count == 2)
    }

    // MARK: Removing

    @Test func removingAnUpcomingOrPastRowKeepsTheCurrentTrackPlaying() {
        let h = playing([Self.a, Self.b, Self.c], at: 1)
        h.controller.remove(h.controller.entries[2].id)
        h.controller.remove(h.controller.entries[0].id)
        #expect(h.controller.queueIDs == ["nd:b"])
        #expect(h.controller.currentIndex == 0)
        #expect(h.controller.status == .playing)
        #expect(h.engine.loads.count == 1)
        #expect(!h.controller.hasNext)
    }

    @Test func removingTheCurrentRowWhilePlayingPlaysTheNextOne() {
        let h = playing([Self.a, Self.b, Self.c])
        h.controller.remove(h.controller.entries[0].id)
        #expect(h.controller.currentTrack?.id == "nd:b")
        #expect(h.controller.wantsToPlay)
        #expect(h.engine.loads.count == 2)
        #expect(h.engine.lastURL?.path(percentEncoded: true) == "/api/stream/nd%3Ab")
    }

    @Test func removingTheCurrentRowWhilePausedSelectsTheNextOneWithoutLoadingOrPlaying() {
        let h = playing([Self.a, Self.b, Self.c])
        h.controller.pause()
        let plays = h.engine.playCount
        h.controller.remove(h.controller.entries[0].id)
        #expect(h.controller.currentTrack?.id == "nd:b")
        #expect(!h.controller.wantsToPlay)
        #expect(h.controller.status == .paused)
        #expect(h.engine.loads.count == 1)
        #expect(h.engine.playCount == plays)
        #expect(h.engine.stopCount == 1)

        // Play loads it.
        h.controller.play()
        #expect(h.engine.loads.count == 2)
        #expect(h.engine.lastURL?.query()?.contains("fresh=") != true)  // no fresh token (a kept-copy query may be there)
    }

    @Test func removingTheCurrentLastRowStopsOnTheNewLastRowWithoutAutoplay() {
        let h = playing([Self.a, Self.b, Self.c], at: 2)
        h.controller.remove(h.controller.entries[2].id)
        #expect(h.controller.currentTrack?.id == "nd:b")
        #expect(!h.controller.wantsToPlay)
        #expect(h.controller.status == .paused)
        #expect(h.engine.loads.count == 1)
        #expect(h.controller.elapsed == 0)
    }

    @Test func removingTheOnlyRowEmptiesThePlayer() {
        let h = playing([Self.a])
        h.controller.remove(h.controller.entries[0].id)
        #expect(h.controller.entries.isEmpty)
        #expect(h.controller.status == .idle)
        #expect(h.nowPlaying.snapshots.last == .some(nil))
        #expect(h.engine.stopCount == 1)
    }

    @Test func aLateCallbackOfARemovedCurrentRowIsIgnored() {
        let h = playing([Self.a, Self.b])
        let removedLoad = h.engine.lastID
        h.controller.pause()
        h.controller.remove(h.controller.entries[0].id)
        h.engine.emit(.ended, id: removedLoad)
        h.engine.emit(.playing, id: removedLoad)
        #expect(h.controller.currentTrack?.id == "nd:b")
        #expect(h.controller.status == .paused)
        #expect(h.engine.loads.count == 1)
    }

    // MARK: Adding

    @Test func playNextGoesRightAfterTheCurrentRowAndAddToQueueAtTheEnd() {
        let h = playing([Self.a, Self.b])
        h.controller.addToQueue([Self.c])
        h.controller.playNext([Self.d, Self.a])
        #expect(h.controller.queueIDs == ["aaaaaaaaaa1", "sc:d", "aaaaaaaaaa1", "nd:b", "sc:c"])
        #expect(h.controller.currentIndex == 0)
        #expect(h.engine.loads.count == 1)
        h.engine.emit(.ended)
        #expect(h.controller.currentTrack?.id == "sc:d")
    }

    @Test func addingToAnEmptyQueueSelectsItPausedWithoutLoading() {
        let h = PlaybackHarness()
        h.controller.addToQueue([Self.a, Self.b])
        #expect(h.controller.currentTrack?.id == "aaaaaaaaaa1")
        #expect(h.controller.status == .paused)
        #expect(!h.controller.wantsToPlay)
        #expect(h.engine.loads.isEmpty)
        #expect(h.session.activations == 0)
        h.controller.play()
        #expect(h.engine.loads.count == 1)
    }

    // MARK: Shuffle

    @Test func shuffleKeepsTheCurrentRowAndHistoryAndShufflesOnlyWhatComesNext() {
        let tracks = [Self.a, Self.b, Self.c, Self.d, Self.e]
        let h = playing(tracks, at: 1)
        let before = h.controller.entries
        h.controller.setShuffle(true)
        let after = h.controller.entries
        #expect(h.controller.isShuffled)
        #expect(after[0].id == before[0].id)
        #expect(after[1].id == before[1].id)
        #expect(h.controller.currentEntry?.id == before[1].id)
        #expect(Set(after[2...].map(\.id)) == Set(before[2...].map(\.id)))
        #expect(h.engine.loads.count == 1)

        // A fixed seed shuffles the same way every time.
        let again = playing(tracks, at: 1)
        again.controller.setShuffle(true)
        #expect(again.controller.queueIDs == h.controller.queueIDs)
    }

    @Test func turningShuffleOffRestoresTheOrderKeepingEditsAndTheCurrentRow() {
        let tracks = [Self.a, Self.b, Self.c, Self.d]
        let h = playing(tracks, at: 0, seed: 3)
        h.controller.setShuffle(true)
        // Edits while shuffled: Play Next, Add to Queue, a removal, a move to another row.
        h.controller.playNext([Self.e])
        h.controller.addToQueue([Self.a])
        let removed = h.controller.entries.first { $0.track.id == "sc:c" }!.id
        h.controller.remove(removed)
        h.engine.emit(.ended)
        let current = h.controller.currentEntry!.id
        #expect(h.controller.currentTrack?.id == "sc:e")

        h.controller.setShuffle(false)
        #expect(!h.controller.isShuffled)
        // The original order without the removed row, Play Next right after the row it followed, the added row
        // at the end; still on the same occurrence.
        #expect(h.controller.queueIDs == ["aaaaaaaaaa1", "sc:e", "nd:b", "sc:d", "aaaaaaaaaa1"])
        #expect(h.controller.currentEntry?.id == current)
        #expect(h.controller.currentIndex == 1)
    }

    @Test func aNewQueueWhileShuffledStartsWithTheChosenTrack() {
        let h = playing([Self.a, Self.b])
        h.controller.setShuffle(true)
        h.controller.play([Self.a, Self.b, Self.c, Self.d, Self.e], startingAt: 3)
        #expect(h.controller.currentIndex == 0)
        #expect(h.controller.currentTrack?.id == "sc:d")
        #expect(Set(h.controller.queueIDs) == ["aaaaaaaaaa1", "nd:b", "sc:c", "sc:d", "sc:e"])
        h.controller.setShuffle(false)
        #expect(h.controller.queueIDs == ["aaaaaaaaaa1", "nd:b", "sc:c", "sc:d", "sc:e"])
        #expect(h.controller.currentIndex == 3)
    }

    @Test func aCorruptSnapshotWithARepeatedIDIsRejected() {
        let rows = [QueueEntry(id: UUID(), track: Self.a), QueueEntry(id: UUID(), track: Self.b)]
        #expect(PlaybackQueue(entries: rows, currentIndex: 0, original: [rows[0].id, rows[0].id, rows[1].id],
                              repeatMode: .off) == nil)
        #expect(PlaybackQueue(entries: [rows[0], rows[0]], currentIndex: 0, original: nil, repeatMode: .off) == nil)
        #expect(PlaybackQueue(entries: rows, currentIndex: 2, original: nil, repeatMode: .off) == nil)
        // Unknown snapshot ids are dropped; unshuffling keeps one row per occurrence.
        var queue = PlaybackQueue(entries: rows, currentIndex: 1, original: [UUID(), rows[1].id], repeatMode: .off)!
        var random = PlaybackRandom(seed: 1)
        queue.setShuffle(false, using: &random)
        #expect(queue.entries.map(\.id) == [rows[1].id, rows[0].id])
        #expect(queue.current?.id == rows[1].id)
    }

    // MARK: Repeat

    @Test func repeatAllStartsOverAfterTheLastTrackAutomaticallyAndOnNext() {
        let h = playing([Self.a, Self.b], at: 1)
        #expect(!h.controller.hasNext)
        h.controller.setRepeatMode(.all)
        #expect(h.controller.hasNext)
        #expect(h.nowPlaying.latest?.hasNext == true)
        h.engine.emit(.ended)
        #expect(h.controller.currentIndex == 0)
        #expect(h.controller.wantsToPlay)
        h.controller.next()
        h.controller.next()
        #expect(h.controller.currentIndex == 0)
    }

    @Test func repeatOneReplaysOnEndButNextStillMovesOn() {
        let h = playing([Self.a, Self.b])
        h.controller.setRepeatMode(.one)
        h.engine.emit(.progress(99))
        h.engine.emit(.ended)
        #expect(h.controller.currentIndex == 0)
        #expect(h.engine.loads.count == 2)
        #expect(h.controller.elapsed == 0)
        #expect(h.controller.wantsToPlay)

        h.controller.next()
        #expect(h.controller.currentIndex == 1)
        // At the last row Next has nowhere to go (repeat-one doesn't wrap a skip), the end replays it.
        #expect(!h.controller.hasNext)
        h.engine.emit(.ready(duration: 100))
        h.engine.emit(.ended)
        #expect(h.controller.currentIndex == 1)
        #expect(h.engine.loads.count == 4)
    }

    @Test func repeatOffStopsAtTheEnd() {
        let h = playing([Self.a])
        h.controller.cycleRepeatMode()
        h.controller.cycleRepeatMode()
        h.controller.cycleRepeatMode()
        #expect(h.controller.repeatMode == .off)
        h.engine.emit(.ended)
        #expect(h.controller.status == .paused)
        #expect(!h.controller.wantsToPlay)
        #expect(h.engine.loads.count == 1)
    }

    @Test func retriesStayBoundedUnderRepeatAll() async {
        let h = playing([Self.a], seed: 1)
        h.controller.setRepeatMode(.all)
        for attempt in 1...3 {
            h.engine.emit(.failed("network"))
            #expect(await waitUntil { h.sleeper.pendingCount == 1 })
            h.sleeper.fireAll()
            #expect(await waitUntil { h.engine.loads.count == attempt + 1 })
        }
        h.engine.emit(.failed("still broken"))
        #expect(h.controller.status == .failed("still broken"))
        #expect(h.controller.currentIndex == 0)
        #expect(h.engine.loads.count == 4)
        #expect(h.sleeper.requested.count == 3)
    }

    // MARK: Pending seek

    @Test func aSeekBeforeReadySurvivesAQueueEditAroundIt() {
        let h = PlaybackHarness()
        h.controller.play([Self.a, Self.b, Self.c], startingAt: 0)
        h.controller.seek(to: 30)
        h.controller.addToQueue([Self.d])
        h.controller.remove(h.controller.entries[2].id)
        h.engine.emit(.ready(duration: 100))
        #expect(h.engine.seeks == [30])
        #expect(h.controller.currentTrack?.id == "aaaaaaaaaa1")
    }
}
