import CryptoKit
import Darwin
import Foundation

/// Downloaded cover bytes kept across launches, in one private folder (Application Support/ReefArtwork: never
/// backed up, readable after the first unlock). An actor, so writes and trims never overlap; reads run beside them (an
/// entry is replaced by a rename, so a reader sees the old one or the new one whole) and never wait for a write's sync.
///
/// Entries are named by a digest of the server and image URL only (no URL, token or index on disk). The folder is
/// opened once without following links and every entry is reached through it (`openat`, `renameat`, `unlinkat`),
/// so a swapped folder or a link, pipe or second hard link planted under an entry name is never read or deleted
/// through. Anything wrong on disk is a miss: the cover is fetched again.
actor ArtworkDiskCache {
    struct Limits: Sendable {
        let maxObjects: Int
        let maxAge: TimeInterval
        /// Over this many bytes in all, the oldest entries go until `trimTargetBytes` remain.
        let highWaterBytes: Int
        let trimTargetBytes: Int
        let maxEntryBytes: Int

        init(maxObjects: Int = 1000, maxAge: TimeInterval = 365 * 24 * 60 * 60, highWaterBytes: Int = 150 << 20,
             trimTargetBytes: Int = 120 << 20, maxEntryBytes: Int = 8 << 20) {
            self.maxObjects = max(maxObjects, 1)
            self.maxAge = maxAge.isFinite ? max(maxAge, 0) : 0
            self.highWaterBytes = max(highWaterBytes, 1)
            self.trimTargetBytes = min(max(trimTargetBytes, 0), self.highWaterBytes)
            self.maxEntryBytes = max(maxEntryBytes, 1)
        }
    }

    private struct Entry {
        let name: String
        let size: Int
        let modified: Date
    }

    static let entrySuffix = ".art"
    private static let temporaryPrefix = ".tmp-"

    private let folder: Int32
    private let limits: Limits
    private let now: @Sendable () -> Date
    /// Entry count and bytes, known after the first scan.
    private var usage: (count: Int, bytes: Int)?

    /// Opens (creating it if needed) the private folder `directory`; nil when it can't be had safely, e.g. it is
    /// a link or someone else's.
    init?(directory: URL, limits: Limits = Limits(), now: @escaping @Sendable () -> Date = { Date() }) {
        let parent = directory.deletingLastPathComponent()
        let name = directory.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              (try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)) != nil
        else { return nil }
        let parentFD = open(parent.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentFD >= 0 else { return nil }
        defer { close(parentFD) }
        if mkdirat(parentFD, name, 0o700) != 0, errno != EEXIST {
            return nil
        }
        let folder = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              fchmod(folder, 0o700) == 0
        else {
            close(folder)
            return nil
        }
        self.folder = folder
        self.limits = limits
        self.now = now
        // Attributes only (not a path the cache reads through): never backed up, protected until first unlock.
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        let protection = FileProtectionType.completeUntilFirstUserAuthentication
        try? FileManager.default.setAttributes([.protectionKey: protection],
                                               ofItemAtPath: directory.path(percentEncoded: false))
    }

    deinit {
        close(folder)
    }

    /// The app's cache, in Application Support.
    static func standard() -> ArtworkDiskCache? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        return ArtworkDiskCache(directory: base.appending(path: "ReefArtwork", directoryHint: .isDirectory))
    }

    /// The entry name for `url` as fetched while connected to `namespace` (the server's base URL).
    static func entryName(namespace: String, url: URL) -> String {
        let digest = SHA256.hash(data: Data("reef-artwork-v1\n\(namespace)\n\(url.absoluteString)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + entrySuffix
    }

    /// The stored bytes, or nil (missing, expired, too big, or not a plain private file). Off the caller's actor, and
    /// without waiting for writes.
    @concurrent
    nonisolated func data(named name: String) async -> Data? {
        if let data = contents(named: name) { return data }
        if Self.isEntryName(name), let entry = plainFile(named: name), isExpired(entry.modified) {
            await removeExpired(named: name)
        }
        return nil
    }

    private func removeExpired(named name: String) {
        // Looked at again here: a write may have replaced it.
        guard let entry = plainFile(named: name), isExpired(entry.modified) else { return }
        remove(named: name)
    }

    /// `data(named:)` on the caller's thread, for the small indexes read once at launch.
    nonisolated func contents(named name: String) -> Data? {
        guard Self.isEntryName(name) else { return nil }
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        let size = Int(info.st_size)
        guard size > 0, size <= limits.maxEntryBytes else { return nil }
        guard !isExpired(Self.modified(info)) else { return nil }
        var data = Data(count: size)
        var total = 0
        while total < size {
            let count = data.withUnsafeMutableBytes { read(file, $0.baseAddress! + total, size - total) }
            guard count > 0 else { return nil }
            total += count
        }
        return data
    }

    /// Keeps `data` under `name` (replacing what was there), then trims if over budget.
    func store(_ data: Data, named name: String) {
        guard Self.isEntryName(name), !data.isEmpty, data.count <= limits.maxEntryBytes else { return }
        if usage == nil {
            usage = scan()
        }
        let temporary = Self.temporaryPrefix + UUID().uuidString
        let file = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return }
        var written = 0
        while written < data.count {
            let count = data.withUnsafeBytes { write(file, $0.baseAddress! + written, data.count - written) }
            guard count > 0 else { break }
            written += count
        }
        let stamped = written == data.count && Self.setModified(file, to: now()) && fsync(file) == 0
        close(file)
        let replaced = plainFile(named: name)
        guard stamped, renameat(folder, temporary, folder, name) == 0 else {
            unlinkat(folder, temporary, 0)
            return
        }
        if var counted = usage {
            if let replaced {
                counted.count -= 1
                counted.bytes -= replaced.size
            }
            usage = (counted.count + 1, counted.bytes + data.count)
        }
        if let usage, usage.count > limits.maxObjects || usage.bytes > limits.highWaterBytes {
            trim()
        }
    }

    /// Forgets one entry (a cover that no longer decodes); only a plain file is removed.
    func remove(named name: String) {
        guard Self.isEntryName(name), let entry = plainFile(named: name), unlinkat(folder, name, 0) == 0 else { return }
        if let counted = usage {
            usage = (counted.count - 1, counted.bytes - entry.size)
        }
    }

    /// Drops expired entries and leftovers of interrupted writes, then the oldest entries while over the object
    /// count, or (past the high-water mark) until the byte target is met.
    func trim() {
        var entries: [Entry] = []
        for name in names() {
            guard let entry = plainFile(named: name) else { continue }
            if name.hasPrefix(Self.temporaryPrefix) || isExpired(entry.modified) {
                unlinkat(folder, name, 0)
            } else {
                entries.append(entry)
            }
        }
        entries.sort { ($0.modified, $0.name) < ($1.modified, $1.name) }
        var bytes = entries.reduce(0) { $0 + $1.size }
        let byteLimit = bytes > limits.highWaterBytes ? limits.trimTargetBytes : limits.highWaterBytes
        var kept = entries[...]
        while let oldest = kept.first, kept.count > limits.maxObjects || bytes > byteLimit {
            kept = kept.dropFirst()
            if unlinkat(folder, oldest.name, 0) == 0 {
                bytes -= oldest.size
            }
        }
        usage = (kept.count, bytes)
    }

    // MARK: - Folder access

    private func scan() -> (count: Int, bytes: Int) {
        let entries = names().filter(Self.isEntryName).compactMap { plainFile(named: $0) }
        return (entries.count, entries.reduce(0) { $0 + $1.size })
    }

    /// Entry and leftover-temporary names in the folder (nothing else is ever touched).
    private func names() -> [String] {
        let copy = dup(folder)
        guard copy >= 0 else { return [] }
        guard let directory = fdopendir(copy) else {
            close(copy)
            return []
        }
        defer { closedir(directory) }
        rewinddir(directory)
        var names: [String] = []
        while let item = readdir(directory) {
            let name = withUnsafeBytes(of: item.pointee.d_name) { buffer in
                String(decoding: buffer.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
            }
            if Self.isEntryName(name) || Self.isTemporaryName(name) {
                names.append(name)
            }
        }
        return names
    }

    /// The entry if it is a plain file with one link, as seen without following links.
    nonisolated private func plainFile(named name: String) -> Entry? {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1
        else { return nil }
        return Entry(name: name, size: Int(info.st_size), modified: Self.modified(info))
    }

    nonisolated private func isExpired(_ modified: Date) -> Bool {
        now().timeIntervalSince(modified) > limits.maxAge
    }

    private static func isEntryName(_ name: String) -> Bool {
        guard name.hasSuffix(entrySuffix) else { return false }
        let digest = name.dropLast(entrySuffix.count)
        return digest.count == 64 && digest.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    private static func isTemporaryName(_ name: String) -> Bool {
        name.hasPrefix(temporaryPrefix) && name.count == temporaryPrefix.count + 36
    }

    private static func modified(_ info: stat) -> Date {
        Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    /// Stamps the store time (the cache's clock), which age and eviction order go by; reads never change it.
    private static func setModified(_ file: Int32, to date: Date) -> Bool {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        let stamp = timespec(tv_sec: Int(seconds), tv_nsec: Int((date.timeIntervalSince1970 - seconds) * 1_000_000_000))
        let times = [stamp, stamp]
        return futimens(file, times) == 0
    }
}
