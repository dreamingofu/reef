import Foundation

/// A row of `GET /api/playlists` (`playlists.summary`): a local playlist without its tracks.
struct PlaylistSummary: Decodable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let count: Int
    /// Total seconds.
    let duration: Double
    /// The first playable track, for the art.
    let coverTrackID: String?
    /// Import placeholders not matched to a song yet.
    let unmatched: Int

    init(id: String, name: String, count: Int, duration: Double = 0, coverTrackID: String? = nil, unmatched: Int = 0) {
        self.id = id
        self.name = name
        self.count = count
        self.duration = duration
        self.coverTrackID = coverTrackID
        self.unmatched = unmatched
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, count, duration, unmatched
        case coverTrackID = "cover_id"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeLocalPlaylistID(forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        count = try container.decodeIfPresent(Int.self, forKey: .count) ?? 0
        duration = try container.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        coverTrackID = try container.decodeIfPresent(String.self, forKey: .coverTrackID).flatMap(TrackID.canonical)
        unmatched = try container.decodeIfPresent(Int.self, forKey: .unmatched) ?? 0
    }
}

/// A local playlist with its tracks: `GET /api/playlists/<id>` and every playlist write's answer.
struct PlaylistDetail: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String
    /// Play order; may hold import placeholders (`pq:…`), which are listed but never played.
    let tracks: [Track]

    init(id: String, name: String, description: String = "", tracks: [Track]) {
        self.id = id
        self.name = name
        self.description = description
        self.tracks = tracks
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, description, tracks
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeLocalPlaylistID(forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        tracks = try container.decode([Track].self, forKey: .tracks)
    }

    var summary: PlaylistSummary {
        PlaylistSummary(id: id, name: name, count: tracks.count,
                        duration: tracks.reduce(0) { $0 + ($1.duration ?? 0) },
                        coverTrackID: tracks.first { !$0.isPlaceholder }?.id,
                        unmatched: tracks.count(where: \.isPlaceholder))
    }
}

/// An album Navidrome added lately (`GET /api/library/recent`, `navidrome.newest_albums`). Its cover comes from
/// `/api/cover/<cover>`; Reef has no album page for library albums, so it is shown, not opened.
struct RecentAlbum: Decodable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let artist: String
    let cover: String?
    let year: Int?

    private enum CodingKeys: String, CodingKey {
        case id, name, artist, cover, year
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        artist = try container.decodeIfPresent(String.self, forKey: .artist) ?? ""
        cover = try container.decodeIfPresent(String.self, forKey: .cover).flatMap { $0.isEmpty ? nil : $0 }
        let year = try container.decodeIfPresent(Int.self, forKey: .year)
        self.year = year.flatMap { $0 > 0 ? $0 : nil }
    }
}

/// `PUT /api/likes/<id>`'s answer: the stored like.
struct LikeResponse: Decodable, Sendable {
    let entry: Track
}

/// A keep running on (or finished by) the server: a row of `GET /api/jobs` (`downloader._new_job`).
struct KeepJob: Decodable, Equatable, Identifiable, Sendable {
    enum Status: Equatable, Sendable {
        case queued, downloading, converting, done, failed
        case other(String)

        init(_ raw: String) {
            switch raw {
            case "queued": self = .queued
            case "downloading": self = .downloading
            case "converting": self = .converting
            case "done": self = .done
            case "error": self = .failed
            default: self = .other(raw)
            }
        }

        /// Still running on the server (`downloader.ACTIVE`).
        var isActive: Bool {
            switch self {
            case .queued, .downloading, .converting: true
            case .done, .failed, .other: false
            }
        }
    }

    let id: String
    let trackID: String
    let title: String
    let artist: String
    let status: Status
    /// 0-100.
    let percent: Double
    let error: String?
    /// What to do about the error (`errors.hint`).
    let hint: String?

    init(id: String, trackID: String, title: String, artist: String = "", status: Status, percent: Double = 0,
         error: String? = nil, hint: String? = nil) {
        self.id = id
        self.trackID = trackID
        self.title = title
        self.artist = artist
        self.status = status
        self.percent = percent
        self.error = error
        self.hint = hint
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, status, percent, error, hint
        case trackID = "video_id"
        case artist = "channel"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        let raw = try container.decode(String.self, forKey: .trackID)
        guard let canonical = TrackID.canonical(raw) else {
            throw DecodingError.dataCorruptedError(forKey: .trackID, in: container, debugDescription: "Not a track id")
        }
        trackID = canonical
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        artist = try container.decodeIfPresent(String.self, forKey: .artist) ?? ""
        status = Status(try container.decode(String.self, forKey: .status))
        percent = min(max(try container.decodeIfPresent(Double.self, forKey: .percent) ?? 0, 0), 100)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        hint = try container.decodeIfPresent(String.self, forKey: .hint)
    }
}

/// What `POST /api/download` did.
enum KeepOutcome: Equatable, Sendable {
    /// 202: a new keep.
    case queued(KeepJob)
    /// 409 "Already keeping": the keep that is still running.
    case alreadyKeeping(KeepJob)
    /// 409 "Already in your library".
    case alreadyKept
}

/// `POST /api/download/batch`'s answer: the keeps it started, and the songs it didn't start with why (`kept`: already
/// on the server, `keeping`: a keep of it is running, `invalid`: it can't be kept).
struct KeepBatchAnswer: Decodable, Equatable, Sendable {
    struct Skip: Decodable, Equatable, Sendable {
        let id: String?
        let reason: String
    }

    let queued: [KeepJob]
    let skipped: [Skip]

    init(queued: [KeepJob], skipped: [Skip]) {
        self.queued = queued
        self.skipped = skipped
    }
}

/// What `DELETE /api/history/<id>` did.
enum KeptDeletionOutcome: Equatable, Sendable {
    case deleted(KeptDeletion)
    /// The route's own 404 (`reason: "not_kept"`): the server keeps no copy of it (deleted elsewhere already).
    case notKept
}

/// `DELETE /api/history/<id>`'s answer: the kept song's copy on the server is gone. `id` is the kept entry's (a lossless
/// upgrade's, when the YouTube id it was kept from was asked); `stillKept` says the asked id is still kept another way.
struct KeptDeletion: Decodable, Equatable, Sendable {
    let id: String
    let upgradedFrom: String?
    /// The file was already gone; only the record went.
    let mediaMissing: Bool
    let rescanned: Bool
    let stillKept: Bool
    /// Deleted, but something after that didn't work (the lyrics file, Navidrome's scan).
    let warning: String?

    init(id: String, upgradedFrom: String? = nil, mediaMissing: Bool = false, rescanned: Bool = true,
         stillKept: Bool = false, warning: String? = nil) {
        self.id = id
        self.upgradedFrom = upgradedFrom
        self.mediaMissing = mediaMissing
        self.rescanned = rescanned
        self.stillKept = stillKept
        self.warning = warning
    }

    private enum CodingKeys: String, CodingKey {
        case deleted, id, rescanned, warning
        case upgradedFrom = "upgraded_from"
        case mediaMissing = "media_missing"
        case stillKept = "still_kept"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Bool.self, forKey: .deleted) else {
            throw DecodingError.dataCorruptedError(forKey: .deleted, in: container, debugDescription: "Not deleted")
        }
        guard let canonical = TrackID.canonical(try container.decode(String.self, forKey: .id)) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "Not a track id")
        }
        id = canonical
        upgradedFrom = try container.decodeIfPresent(String.self, forKey: .upgradedFrom).flatMap(TrackID.canonical)
        mediaMissing = try container.decodeIfPresent(Bool.self, forKey: .mediaMissing) ?? false
        rescanned = try container.decodeIfPresent(Bool.self, forKey: .rescanned) ?? false
        stillKept = try container.decodeIfPresent(Bool.self, forKey: .stillKept) ?? false
        warning = try container.decodeIfPresent(String.self, forKey: .warning).flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension KeyedDecodingContainer {
    func decodeLocalPlaylistID(forKey key: Key) throws -> String {
        let raw = try decode(String.self, forKey: key)
        guard let id = BrowseID.localPlaylist(raw) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Not a playlist id")
        }
        return id
    }
}
