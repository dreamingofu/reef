import Foundation
import Observation

/// The searches the listener submitted, newest first, kept on this iPhone per server (in the app's defaults; the
/// fixture app's are emptied at every launch). Only submitted text is recorded, never what is typed on the way, and
/// never a link other than a YouTube one (no credentials, no other site's tokens). The same text in another case counts
/// once, as last typed. At most `limit` per server; another server's never show.
@MainActor
@Observable
final class SearchHistory {
    static let limit = 20
    /// Longer text isn't a search worth repeating (a pasted paragraph).
    static let maxLength = 200
    static let keyPrefix = "searchHistory.v1."

    @ObservationIgnored private let defaults: UserDefaults
    /// Read once per server, then kept in step with what is written. Not observed itself (a read fills it, and views
    /// read while they draw): `revision` is, bumped by every write.
    @ObservationIgnored private var cache: [ServerAddress: [String]] = [:]
    private var revision = 0

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The recent searches on `server`, newest first.
    func entries(on server: ServerAddress) -> [String] {
        _ = revision
        if let cached = cache[server] {
            return cached
        }
        let stored = (defaults.array(forKey: Self.key(for: server)) as? [String] ?? [])
            .compactMap(Self.recordable)
        let entries = Self.deduplicated(stored)
        cache[server] = entries
        return entries
    }

    /// The recent searches on `server` that hold `text` (at most `limit` of them), newest first.
    func matches(_ text: String, on server: ServerAddress, limit: Int = 3) -> [String] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return Array(entries(on: server).prefix(limit)) }
        return Array(entries(on: server).filter { $0.localizedStandardContains(needle) }.prefix(limit))
    }

    /// Records a submitted search; anything `recordable` refuses is left out.
    func record(_ query: String, on server: ServerAddress) {
        guard let text = Self.recordable(query) else { return }
        save([text] + entries(on: server).filter { !Self.same($0, text) }, on: server)
    }

    func remove(_ query: String, on server: ServerAddress) {
        save(entries(on: server).filter { !Self.same($0, query) }, on: server)
    }

    func clear(on server: ServerAddress) {
        cache[server] = []
        defaults.removeObject(forKey: Self.key(for: server))
        revision += 1
    }

    /// Trimmed, non-empty, not too long, and not a link (a YouTube link is fine: it is a search the field takes).
    static func recordable(_ query: String) -> String? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maxLength,
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        if LinkResult.isSupportedLink(text) {
            let withScheme = text.contains("://") ? text : "https://" + text
            guard let parts = URLComponents(string: withScheme), parts.user == nil, parts.password == nil else {
                return nil
            }
            return text
        }
        // Any other link or address (it may carry a session or a password) isn't kept.
        if text.contains("://") || text.contains("@") && !text.contains(" ") {
            return nil
        }
        return text
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        a.caseInsensitiveCompare(b) == .orderedSame
    }

    private static func deduplicated(_ entries: [String]) -> [String] {
        var out: [String] = []
        for entry in entries where !out.contains(where: { same($0, entry) }) {
            out.append(entry)
        }
        return Array(out.prefix(limit))
    }

    private func save(_ entries: [String], on server: ServerAddress) {
        let bounded = Self.deduplicated(entries)
        cache[server] = bounded
        defaults.set(bounded, forKey: Self.key(for: server))
        revision += 1
    }

    static func key(for server: ServerAddress) -> String {
        keyPrefix + server.text
    }
}
