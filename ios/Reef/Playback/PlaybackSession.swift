import CryptoKit
import Foundation

/// What the player saves per server so a relaunch comes back where it was, paused: the queue (occurrences,
/// placeholders included), the current row, its position and the shuffle / repeat modes. Never imported from the
/// web player.
///
/// Tracks are stored in their own shape (`StoredTrack`), not `Track.encode` (a mutation body without `nd_id` or a
/// placeholder's match key).
struct PlaybackSession: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version: Int
    var entries: [StoredEntry]
    /// The current occurrence.
    var current: UUID?
    /// Seconds into the current track.
    var position: Double
    /// The unshuffled order while shuffle is on.
    var original: [UUID]?
    var repeatMode: RepeatMode

    struct StoredEntry: Codable, Equatable, Sendable {
        let id: UUID
        let track: StoredTrack
    }

    /// Every field playback needs, `nd_id` and a placeholder's match key included.
    struct StoredTrack: Codable, Equatable, Sendable {
        let id: String
        let title: String
        let artist: String
        let album: String?
        let duration: Double?
        let albumID: String?
        let artists: [StoredArtist]
        let libraryID: String?
        /// The server said it is kept, so its saved file is asked for first (nil in a session saved before this).
        let kept: Bool?
        let explicit: Bool
        let matchKey: String?

        init(_ track: Track) {
            id = track.id
            title = track.title
            artist = track.artist
            album = track.album
            duration = track.duration
            albumID = track.albumID
            artists = track.artists.map { StoredArtist(name: $0.name, id: $0.id) }
            libraryID = track.libraryID
            kept = track.kept
            explicit = track.explicit
            matchKey = track.matchKey
        }

        /// The track, or nil when its id isn't one Reef accepts (a corrupt or edited file).
        var track: Track? {
            let valid = TrackID.isPlaceholder(id) || TrackID.canonical(id) == id
            guard valid, duration.map({ $0.isFinite && $0 > 0 }) ?? true else { return nil }
            return Track(id: id, title: title, artist: artist, album: album, duration: duration,
                         albumID: albumID.flatMap(BrowseID.album),
                         artists: artists.map { ArtistCredit(name: $0.name, id: $0.id) },
                         kept: kept, libraryID: libraryID.flatMap { TrackID.canonical("nd:" + $0) == nil ? nil : $0 },
                         explicit: explicit, matchKey: matchKey)
        }
    }

    struct StoredArtist: Codable, Equatable, Sendable {
        let name: String
        let id: String?
    }

    init(queue: PlaybackQueue, position: Double) {
        version = Self.currentVersion
        entries = queue.entries.map { StoredEntry(id: $0.id, track: StoredTrack($0.track)) }
        current = queue.current?.id
        self.position = position.isFinite ? max(0, position) : 0
        original = queue.original
        repeatMode = queue.repeatMode
    }

    /// The queue to restore and the position in its current track, or nil when the session doesn't hold together
    /// (unknown version, a bad track, a current row that isn't there).
    func restored() -> (queue: PlaybackQueue, position: Double)? {
        guard version == Self.currentVersion, !entries.isEmpty else { return nil }
        var rows: [QueueEntry] = []
        for entry in entries {
            guard let track = entry.track.track else { return nil }
            rows.append(QueueEntry(id: entry.id, track: track))
        }
        guard let current, let index = rows.firstIndex(where: { $0.id == current }),
              let queue = PlaybackQueue(entries: rows, currentIndex: index, original: original, repeatMode: repeatMode)
        else { return nil }
        let limit = rows[index].track.duration ?? .greatestFiniteMagnitude
        let position = position.isFinite ? min(max(0, position), limit) : 0
        return (queue, position)
    }
}

/// Where sessions are kept: one per server.
@MainActor
protocol PlaybackSessionStoring: AnyObject {
    func load(for server: ServerAddress) -> PlaybackSession?
    func save(_ session: PlaybackSession?, for server: ServerAddress)
}

/// A JSON file per server under a directory (Application Support in the app, a scratch folder in tests), written
/// atomically so a crash mid-write leaves the previous session.
@MainActor
final class FileSessionStore: PlaybackSessionStoring {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// The app's own store: `Application Support/PlaybackSessions`.
    static func standard() -> FileSessionStore? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        return FileSessionStore(directory: base.appending(path: "PlaybackSessions", directoryHint: .isDirectory))
    }

    func fileURL(for server: ServerAddress) -> URL {
        let digest = SHA256.hash(data: Data(server.text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "session-\(digest).json", directoryHint: .notDirectory)
    }

    func load(for server: ServerAddress) -> PlaybackSession? {
        guard let data = try? Data(contentsOf: fileURL(for: server)) else { return nil }
        do {
            return try JSONDecoder().decode(PlaybackSession.self, from: data)
        } catch {
            Log.playback.error("Saved session unreadable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func save(_ session: PlaybackSession?, for server: ServerAddress) {
        let url = fileURL(for: server)
        do {
            guard let session else {
                if FileManager.default.fileExists(atPath: url.path()) {
                    try FileManager.default.removeItem(at: url)
                }
                return
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(session)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Log.playback.error("Saving the session failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
