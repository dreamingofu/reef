/// A list or check that loads over the network.
enum LoadState<Value: Equatable & Sendable>: Equatable, Sendable {
    case idle
    case loading
    case loaded(Value)
    case failed(String)
}

extension LoadState {
    var value: Value? {
        if case .loaded(let value) = self { return value }
        return nil
    }

    var isLoaded: Bool { value != nil }

    /// Its answer is still to come.
    var isPending: Bool { self == .idle || self == .loading }
}

/// Writes the server confirmed while reads of the same list were on their way. Such a read's snapshot may predate
/// a write, so the write is replayed onto it: neither the write nor the read's other rows are dropped, and a
/// first load that overlapped a write still ends.
struct ConfirmedWrites<Write> {
    private var writes: [(sequence: Int, write: Write)] = []
    private var sequence = 0
    /// Each read on its way: the write sequence when it started.
    private var readStarts: [Int: Int] = [:]
    private var lastRead = 0

    /// Starts a read. Tokens only grow (across `reset` too), so a later read always has a larger one.
    mutating func startRead() -> Int {
        lastRead += 1
        readStarts[lastRead] = sequence
        return lastRead
    }

    /// Notes a confirmed write; it is kept only while a read that may predate it is on its way.
    mutating func record(_ write: Write) {
        sequence += 1
        guard !readStarts.isEmpty else { return }
        writes.append((sequence, write))
    }

    /// Ends read `token` (published or not) and returns the writes confirmed since it started, oldest first.
    mutating func finishRead(_ token: Int) -> [Write] {
        guard let start = readStarts.removeValue(forKey: token) else { return [] }
        let newer = writes.filter { $0.sequence > start }.map(\.write)
        let oldestStart = readStarts.values.min() ?? sequence
        writes.removeAll { $0.sequence <= oldestStart }
        return newer
    }

    /// Forgets every read and write (the server changed); reads still on their way get nothing back.
    mutating func reset() {
        writes = []
        readStarts = [:]
    }
}
