import Foundation

/// One row of the play queue. The same song can be queued more than once; each occurrence has its own `id`, so
/// edits, the current row and a placeholder's match always refer to the occurrence, never to "the" song.
struct QueueEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    /// The song. A placeholder's occurrence keeps its `id` when `/api/match` replaces the track.
    var track: Track
}

enum RepeatMode: String, Codable, CaseIterable, Sendable {
    case off
    /// The queue starts over after its last track.
    case all
    /// The current track plays again when it ends; Next still moves on.
    case one

    /// Off → all → one → off, like the system players' repeat button.
    var following: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }
}

/// The queue's rows, the current one and the shuffle / repeat modes: pure value logic, the web player's queue core
/// (`Q` in `static/app.js`) over occurrences. `PlaybackController` decides what to load; this only orders rows.
///
/// Shuffling keeps the current row first and shuffles what comes after it; `original` remembers the order to
/// restore. Every edit made while shuffled is applied to that snapshot too: removals leave it, Play Next goes right
/// after the current row in both, Add to Queue goes to the end (so turning shuffle off appends it in queue order).
struct PlaybackQueue: Equatable, Sendable {
    private(set) var entries: [QueueEntry] = []
    private(set) var currentIndex: Int?
    /// The unshuffled order (occurrence ids), while shuffle is on.
    private(set) var original: [UUID]?
    var repeatMode: RepeatMode = .off

    var isShuffled: Bool { original != nil }

    var current: QueueEntry? {
        guard let currentIndex, entries.indices.contains(currentIndex) else { return nil }
        return entries[currentIndex]
    }

    /// The rows after the current one.
    var upcoming: ArraySlice<QueueEntry> {
        guard let currentIndex else { return entries[...] }
        return entries[(currentIndex + 1)...]
    }

    /// The rows before the current one.
    var history: ArraySlice<QueueEntry> {
        guard let currentIndex else { return [] }
        return entries[..<currentIndex]
    }

    func index(of id: UUID) -> Int? {
        entries.firstIndex { $0.id == id }
    }

    /// Where the listener's Next goes: the following row, or the first one when repeating all. Repeat-one doesn't
    /// hold a manual skip.
    var nextIndex: Int? {
        guard let currentIndex, !entries.isEmpty else { return nil }
        if currentIndex + 1 < entries.count { return currentIndex + 1 }
        return repeatMode == .all ? 0 : nil
    }

    /// Where the queue goes when the current track ends by itself: the same row for repeat-one, else `nextIndex`.
    var automaticNextIndex: Int? {
        repeatMode == .one ? currentIndex : nextIndex
    }

    // MARK: - Building

    init() {}

    /// A queue restored as it was saved; `nil` when the parts don't fit together (a repeated occurrence id in the
    /// rows or the snapshot, a current row out of range). Snapshot ids of rows no longer queued are dropped, as
    /// removals while shuffled do.
    init?(entries: [QueueEntry], currentIndex: Int?, original: [UUID]?, repeatMode: RepeatMode) {
        guard Set(entries.map(\.id)).count == entries.count else { return nil }
        if let currentIndex, !entries.indices.contains(currentIndex) { return nil }
        if currentIndex == nil, !entries.isEmpty { return nil }
        if let original, Set(original).count != original.count { return nil }
        self.entries = entries
        self.currentIndex = currentIndex
        if let original {
            let present = Set(entries.map(\.id))
            self.original = original.filter(present.contains)
        }
        self.repeatMode = repeatMode
    }

    /// Replaces every row with `tracks`, `tracks[index]` current. Shuffle stays on if it was: the chosen track
    /// plays first and the rest follows in random order.
    mutating func replace<R: RandomNumberGenerator>(with tracks: [Track], startingAt index: Int,
                                                    using random: inout R) {
        let fresh = tracks.map { QueueEntry(id: UUID(), track: $0) }
        guard fresh.indices.contains(index) else {
            entries = []
            currentIndex = nil
            original = original.map { _ in [] }
            return
        }
        if isShuffled {
            var others = fresh
            let first = others.remove(at: index)
            others.shuffle(using: &random)
            entries = [first] + others
            currentIndex = 0
            original = fresh.map(\.id)
        } else {
            entries = fresh
            currentIndex = index
        }
    }

    mutating func select(_ index: Int) {
        guard entries.indices.contains(index) else { return }
        currentIndex = index
    }

    // MARK: - Editing

    /// What removing a row did to the current one.
    enum Removal: Equatable {
        case notFound
        /// Another row went; the current one stays current.
        case other
        /// The current row went: `replacement` is current now (the row that followed it, else the new last row),
        /// nil when the queue is empty. `wasLast` says no row followed it.
        case current(replacement: Int?, wasLast: Bool)
    }

    mutating func remove(_ id: UUID) -> Removal {
        guard let index = index(of: id) else { return .notFound }
        entries.remove(at: index)
        original?.removeAll { $0 == id }
        guard let currentIndex else { return .other }
        if index < currentIndex {
            self.currentIndex = currentIndex - 1
            return .other
        }
        if index > currentIndex {
            return .other
        }
        if entries.isEmpty {
            self.currentIndex = nil
            return .current(replacement: nil, wasLast: true)
        }
        let wasLast = index >= entries.count
        let replacement = min(index, entries.count - 1)
        self.currentIndex = replacement
        return .current(replacement: replacement, wasLast: wasLast)
    }

    /// Moves upcoming rows, `List.onMove` style: `offsets` and `destination` count from the first upcoming row.
    mutating func moveUpcoming(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let base = (currentIndex ?? -1) + 1
        guard base <= entries.count, offsets.allSatisfy({ base + $0 < entries.count }),
              (0...(entries.count - base)).contains(destination) else { return }
        var upcoming = Array(entries[base...])
        let moving = offsets.map { upcoming[$0] }
        let before = offsets.count(where: { $0 < destination })
        for offset in offsets.reversed() {
            upcoming.remove(at: offset)
        }
        upcoming.insert(contentsOf: moving, at: destination - before)
        entries.replaceSubrange(base..., with: upcoming)
    }

    /// Right after the current row (Play Next), in the queue and, while shuffled, in the snapshot.
    mutating func insertNext(_ tracks: [Track]) -> [UUID] {
        let fresh = tracks.map { QueueEntry(id: UUID(), track: $0) }
        guard !fresh.isEmpty else { return [] }
        let at = (currentIndex ?? -1) + 1
        entries.insert(contentsOf: fresh, at: min(at, entries.count))
        if currentIndex == nil {
            currentIndex = 0
        }
        if var original, let current = current, let position = original.firstIndex(of: current.id) {
            original.insert(contentsOf: fresh.map(\.id), at: position + 1)
            self.original = original
        }
        return fresh.map(\.id)
    }

    /// At the end (Add to Queue). The snapshot is left alone: unshuffling appends these in queue order.
    mutating func append(_ tracks: [Track]) -> [UUID] {
        let fresh = tracks.map { QueueEntry(id: UUID(), track: $0) }
        guard !fresh.isEmpty else { return [] }
        entries.append(contentsOf: fresh)
        if currentIndex == nil {
            currentIndex = 0
        }
        return fresh.map(\.id)
    }

    /// The occurrence `id` is now `track` (a resolved placeholder); its place in the queue and the snapshot stays.
    mutating func replaceTrack(of id: UUID, with track: Track) -> Bool {
        guard let index = index(of: id) else { return false }
        entries[index].track = track
        return true
    }

    // MARK: - Modes

    /// Shuffle on: the history and the current row stay, only the upcoming rows are shuffled. Off: the snapshot
    /// order comes back with the current row still current; rows added meanwhile follow in queue order.
    mutating func setShuffle<R: RandomNumberGenerator>(_ on: Bool, using random: inout R) {
        guard on != isShuffled else { return }
        if on {
            original = entries.map(\.id)
            let base = (currentIndex ?? -1) + 1
            var upcoming = Array(entries[base...])
            upcoming.shuffle(using: &random)
            entries.replaceSubrange(base..., with: upcoming)
        } else {
            let snapshot = original ?? []
            original = nil
            let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var seen = Set<UUID>()
            let base = snapshot.filter { seen.insert($0).inserted }.compactMap { byID[$0] }
            let inBase = Set(base.map(\.id))
            let restored = base + entries.filter { !inBase.contains($0.id) }
            let currentID = current?.id
            entries = restored
            currentIndex = currentID.flatMap { id in restored.firstIndex { $0.id == id } }
                ?? (restored.isEmpty ? nil : 0)
        }
    }
}
