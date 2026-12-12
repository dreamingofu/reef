import Foundation
import Observation

/// Lyrics as the Now Playing view shows them.
enum Lyrics: Equatable, Sendable {
    /// Timed lines, sorted; `offset` (seconds, + = lyrics later) shifts them against the audio.
    case synced([LyricLine], offset: Double)
    case plain([String])
    case instrumental
    /// The server has none for this track.
    case none

    /// What the server answered: synced lines when they parse, else plain text, else instrumental.
    init(_ answer: LyricsAnswer?) {
        guard let answer else {
            self = .none
            return
        }
        let offset = Double(answer.offsetMilliseconds) / 1000
        if let synced = answer.synced {
            let lines = LyricLine.parseLRC(synced)
            if !lines.isEmpty {
                self = .synced(lines, offset: offset)
                return
            }
        }
        let text = answer.plain ?? answer.synced.map(LyricLine.stripTimestamps)
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self = .plain(text.components(separatedBy: .newlines))
        } else if answer.instrumental {
            self = .instrumental
        } else {
            self = .none
        }
    }

    /// The synced line being sung at `elapsed` audio seconds, or nil (before the first line, or not synced).
    func activeLine(at elapsed: Double) -> Int? {
        guard case .synced(let lines, let offset) = self else { return nil }
        return LyricLine.index(in: lines, at: elapsed - offset)
    }

    /// The audio position of synced line `index` (`M.seekTime`).
    func seekTime(ofLine index: Int) -> Double? {
        guard case .synced(let lines, let offset) = self, lines.indices.contains(index) else { return nil }
        return max(0, lines[index].time + offset)
    }
}

struct LyricLine: Equatable, Sendable {
    /// Seconds into the track.
    let time: Double
    let text: String

    /// LRC (`[mm:ss.xx] text`, several stamps per line allowed, `[offset:±ms]` makes lyrics appear sooner),
    /// like the web player's `parseLRC`. Lines without a stamp and enhanced word stamps (`<mm:ss.xx>`) are dropped.
    static func parseLRC(_ lrc: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        var offset: Double = 0
        for raw in lrc.components(separatedBy: .newlines) {
            var line = Substring(raw.trimmingCharacters(in: .whitespaces))
            if let value = offsetTag(line) {
                offset = value
                continue
            }
            var times: [Double] = []
            while let (time, rest) = stamp(line) {
                times.append(time)
                line = rest
            }
            guard !times.isEmpty else { continue }
            let text = removeWordStamps(String(line))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            lines += times.map { LyricLine(time: $0, text: text) }
        }
        return lines.map { LyricLine(time: max(0, $0.time - offset), text: $0.text) }
            .enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    /// Text of LRC lines without their stamps (when nothing in it parses as timed lines).
    static func stripTimestamps(_ lrc: String) -> String {
        lrc.components(separatedBy: .newlines).map { raw in
            var line = Substring(raw.trimmingCharacters(in: .whitespaces))
            while let (_, rest) = stamp(line) {
                line = rest
            }
            return String(line)
        }.joined(separator: "\n")
    }

    /// The last line starting at or before `time`, or nil.
    static func index(in lines: [LyricLine], at time: Double) -> Int? {
        var low = 0
        var high = lines.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }

    /// `[m:ss]`, `[mm:ss.x]`, `[mmm:ss.xxx]` (also `:` before the fraction) and what follows it.
    private static func stamp(_ line: Substring) -> (Double, Substring)? {
        guard line.first == "[", let close = line.firstIndex(of: "]") else { return nil }
        let inner = line[line.index(after: line.startIndex)..<close]
        let parts = inner.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, (1...3).contains(parts[0].count), parts[0].allSatisfy(\.isASCIIDigit),
              let minutes = Double(parts[0]) else { return nil }
        let secondsPart = parts[1]
        let pieces = secondsPart.split(omittingEmptySubsequences: false) { $0 == "." || $0 == ":" }
        guard (1...2).contains(pieces.count), (1...2).contains(pieces[0].count), pieces[0].allSatisfy(\.isASCIIDigit),
              let seconds = Double(pieces[0]) else { return nil }
        var fraction: Double = 0
        if pieces.count == 2 {
            let digits = pieces[1]
            guard (1...3).contains(digits.count), digits.allSatisfy(\.isASCIIDigit), let value = Double(digits) else {
                return nil
            }
            fraction = value / pow(10, Double(digits.count))
        }
        let rest = line[line.index(after: close)...].drop { $0 == " " || $0 == "\t" }
        return (minutes * 60 + seconds + fraction, rest)
    }

    private static func offsetTag(_ line: Substring) -> Double? {
        let lower = line.lowercased()
        guard lower.hasPrefix("[offset:"), lower.hasSuffix("]") else { return nil }
        let value = lower.dropFirst("[offset:".count).dropLast().trimmingCharacters(in: .whitespaces)
        guard let milliseconds = Int(value) else { return nil }
        return Double(milliseconds) / 1000
    }

    private static func removeWordStamps(_ text: String) -> String {
        text.replacing(#/<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>/#, with: "")
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// The current track's lyrics, loaded when Now Playing shows them. One answer per track and server; a request for
/// a track or server that is no longer current is cancelled, and a late answer is dropped.
@MainActor
@Observable
final class LyricsModel {
    enum State: Equatable {
        case idle
        case loading
        case loaded(Lyrics)
        case failed(String)
    }

    private(set) var state: State = .idle
    /// The track and server `state` is about.
    private(set) var subject: Subject?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    struct Subject: Hashable {
        let trackID: String
        let server: ServerAddress
    }

    /// The state for `track` on `server`: loading until its own answer arrived.
    func state(for track: Track, on server: ServerAddress) -> State {
        subject == Subject(trackID: track.id, server: server) ? state : .loading
    }

    /// Loads `track`'s lyrics unless they're loaded (or loading) already; `force` tries again after a failure.
    func load(_ track: Track, using api: ReefAPI, force: Bool = false) {
        let wanted = Subject(trackID: track.id, server: api.server)
        if !force, subject == wanted, state != .idle, !isFailed { return }
        task?.cancel()
        generation += 1
        let current = generation
        subject = wanted
        guard !track.isPlaceholder else {
            state = .loaded(.none)
            return
        }
        state = .loading
        task = Task {
            let result: State
            do {
                result = .loaded(Lyrics(try await api.lyrics(for: track)))
            } catch {
                result = .failed(ReefAPIError.message(for: error))
            }
            guard current == self.generation, !Task.isCancelled, self.subject == wanted else { return }
            self.state = result
        }
    }

    /// Forget everything (a server change).
    func reset() {
        task?.cancel()
        generation += 1
        subject = nil
        state = .idle
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}
