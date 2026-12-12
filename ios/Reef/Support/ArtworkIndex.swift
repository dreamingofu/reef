import CryptoKit
import Foundation

/// A small bounded table of artwork choices per server, kept across launches: which Spotify art a song has, which
/// photo an artist has. One file per server and table in an `ArtworkDiskCache` folder of its own, so it gets the same
/// private, never backed up, link-safe storage as the covers.
///
/// Rows are named by a digest of what they are about; nothing in the file names the server, a song or a search. A row
/// counts for `maxAge` from when it was written. A file that is too big, of another version or edited is read as empty,
/// and a row that isn't `isValid` is dropped. Without a disk it is memory only.
@MainActor
final class ArtworkIndex<Value: Codable & Sendable> {
    struct Row: Codable, Sendable {
        let value: Value
        /// When it was written, in whole seconds since 1970.
        let time: Int

        var date: Date { Date(timeIntervalSince1970: TimeInterval(time)) }
    }

    private struct File: Codable, Sendable {
        let version: Int
        let rows: [String: Row]
    }

    private let table: String
    private let disk: ArtworkDiskCache?
    private let maxRows: Int
    private let maxAge: TimeInterval
    private let now: @MainActor () -> Date
    private let isValid: (Value) -> Bool
    private(set) var namespace: String?
    private var rows: [String: Row] = [:]
    private var isDirty = false
    /// The write waiting for its moment, and the last one started: writes land in order.
    private var pending: Task<Void, Never>?
    private var writing: Task<Void, Never>?
    /// What each file will hold once its last write lands, so a quick return to a server never reads it too early.
    private var landing: [String: (id: Int, rows: [String: Row])] = [:]
    private var lastWrite = 0

    init(table: String, disk: ArtworkDiskCache?, maxRows: Int, maxAge: TimeInterval,
         now: @escaping @MainActor () -> Date, isValid: @escaping (Value) -> Bool) {
        self.table = table
        self.disk = disk
        self.maxRows = max(maxRows, 1)
        self.maxAge = maxAge
        self.now = now
        self.isValid = isValid
    }

    /// Switches to a server's table (read here, at launch or on a server change), writing the old one's changes.
    func select(_ namespace: String?) {
        guard namespace != self.namespace else { return }
        write()
        self.namespace = namespace
        rows = [:]
        guard let namespace else { return }
        if let landing = landing[fileName(namespace)] {
            rows = landing.rows
            return
        }
        guard let data = disk?.contents(named: fileName(namespace)), data.count <= Self.maxFileBytes,
              let file = try? JSONDecoder().decode(File.self, from: data), file.version == Self.version
        else { return }
        rows = file.rows.filter { key, row in Self.isKey(key) && counts(row) && isValid(row.value) }
        trim()
    }

    /// The row about `parts`, if it still counts.
    func row(_ parts: [String?]) -> Row? {
        guard let row = rows[Self.key(parts)], counts(row) else { return nil }
        return row
    }

    func set(_ value: Value, for parts: [String?]) {
        guard namespace != nil, isValid(value) else { return }
        rows[Self.key(parts)] = Row(value: value, time: Int(now().timeIntervalSince1970))
        trim()
        changed()
    }

    func remove(_ parts: [String?]) {
        guard rows.removeValue(forKey: Self.key(parts)) != nil else { return }
        changed()
    }

    /// Forgets this server's table, on disk too, without waiting for a quiet moment.
    func removeAll() {
        rows = [:]
        isDirty = true
        write()
    }

    /// Writes what changed now (the app is leaving the foreground) and waits for it.
    func flush() async {
        write()
        await writing?.value
    }

    // MARK: - Writing

    /// Many answers land together: one write a moment later holds them all.
    private func changed() {
        isDirty = true
        guard disk != nil, pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.write()
        }
    }

    private func write() {
        pending?.cancel()
        pending = nil
        guard isDirty, let disk, let namespace else { return }
        isDirty = false
        let name = fileName(namespace)
        let file = File(version: Self.version, rows: rows)
        lastWrite += 1
        let id = lastWrite
        landing[name] = (id, rows)
        writing = Task(priority: .utility) { [writing, weak self] in
            await writing?.value
            if !file.rows.isEmpty, let data = await Self.encode(file) {
                await disk.store(data, named: name)
            } else {
                await disk.remove(named: name)
            }
            self?.landed(name, id: id)
        }
    }

    private func landed(_ name: String, id: Int) {
        if landing[name]?.id == id {
            landing[name] = nil
        }
    }

    @concurrent
    private static func encode(_ file: File) async -> Data? {
        try? JSONEncoder().encode(file)
    }

    // MARK: - Rows

    private func counts(_ row: Row) -> Bool {
        let age = now().timeIntervalSince(row.date)
        // A row from the future (the clock was wrong) would never expire.
        return age >= -60 && age <= maxAge
    }

    private func trim() {
        guard rows.count > maxRows else { return }
        for (key, _) in rows.sorted(by: { ($0.value.time, $0.key) < ($1.value.time, $1.key) }).prefix(rows.count - maxRows) {
            rows[key] = nil
        }
    }

    private func fileName(_ namespace: String) -> String {
        Self.digest(["reef-artwork-index-v1", table, namespace]) + ArtworkDiskCache.entrySuffix
    }

    private static var version: Int { 1 }
    private static var maxFileBytes: Int { 1 << 20 }

    private static func key(_ parts: [String?]) -> String {
        digest(parts)
    }

    private static func isKey(_ key: String) -> Bool {
        key.count == 64 && key.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// Each part with its length, so no two lists of parts read the same.
    private static func digest(_ parts: [String?]) -> String {
        let text = parts.map { part in part.map { "\($0.utf8.count):\($0)" } ?? "-" }.joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension ArtworkDiskCache {
    /// The app's folder for artwork choices, beside the covers' own: a few small files, one per server and table.
    static func standardIndexes() -> ArtworkDiskCache? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        return ArtworkDiskCache(directory: base.appending(path: "ReefArtworkChoices", directoryHint: .isDirectory),
                                limits: Limits(maxObjects: 16, highWaterBytes: 8 << 20, trimTargetBytes: 4 << 20,
                                               maxEntryBytes: 1 << 20))
    }
}
