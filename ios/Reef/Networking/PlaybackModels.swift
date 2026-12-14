import Foundation

/// The settings playback depends on, from `GET /api/settings` (`{values: {...}, schema: [...], library?}`). Only these
/// values are read, and each must be there as a bool (the server always sends them): an answer without them leaves
/// the policy unknown instead of assuming defaults. Settings are the server's: the app never changes them.
struct PlaybackSettings: Decodable, Equatable, Sendable {
    /// "Play kept songs from your library" (`prefer_library`, on unless set off).
    let preferLibrary: Bool
    /// "Personalise YouTube Music" (`yt_personalize`, off unless set on).
    let personalize: Bool
    /// YouTube Music itself (`ytmusic`); personalisation reports go nowhere without it.
    let ytMusic: Bool
    /// The server's saved-music library; nil from an older server, which lists `nd` among its sources instead.
    let library: Library?

    /// `library: {enabled}`. A server that sends it also answers a retired provider's id from the song's saved copy
    /// only; an older one would ask that provider.
    struct Library: Decodable, Equatable, Sendable {
        /// Kept tracks have a Navidrome copy to stream (`nd_id`).
        let enabled: Bool
    }

    init(preferLibrary: Bool, personalize: Bool, ytMusic: Bool, library: Library? = nil) {
        self.preferLibrary = preferLibrary
        self.personalize = personalize
        self.ytMusic = ytMusic
        self.library = library
    }

    private enum CodingKeys: String, CodingKey {
        case values, library
    }

    private enum ValueKeys: String, CodingKey {
        case preferLibrary = "prefer_library"
        case personalize = "yt_personalize"
        case ytMusic = "ytmusic"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let values = try container.nestedContainer(keyedBy: ValueKeys.self, forKey: .values)
        preferLibrary = try values.decode(Bool.self, forKey: .preferLibrary)
        personalize = try values.decode(Bool.self, forKey: .personalize)
        ytMusic = try values.decode(Bool.self, forKey: .ytMusic)
        library = try container.decodeIfPresent(Library.self, forKey: .library)
    }
}

/// What a server allows the player to do, known once `/api/sources` and `/api/settings` both answered.
struct StreamPolicy: Equatable, Sendable {
    /// The keys the server lists (`yt`, `sc`, `sp`, `ap`; an older one also `nd` and retired providers).
    let enabledSources: Set<String>
    let settings: PlaybackSettings

    /// The server has its library (Navidrome) set up: its own word, or an older server's source list.
    var libraryEnabled: Bool { settings.library?.enabled ?? enabledSources.contains("nd") }

    /// Kept tracks stream their Navidrome copy (`nd_id`), like the web player's `L.streamId`.
    var usesLibraryCopies: Bool { libraryEnabled && settings.preferLibrary }

    /// Plays and progress of YouTube tracks are reported for personalisation (both settings on).
    var reportsPersonalization: Bool { settings.personalize && settings.ytMusic }

    /// The id to stream for `track`: its library copy when allowed and that copy hasn't failed for this
    /// selection, else the track's own canonical id while its source is enabled; nil when neither may be used.
    ///
    /// A retired provider's song only ever plays a saved copy: the library's, whatever `prefer_library` says, else its
    /// own id on a server that answers that from the saved file. Never on an older server, which would still ask the
    /// provider, and not when the server says the song isn't kept.
    func streamID(for track: Track, libraryCopyFailed: Bool) -> String? {
        let key = track.sourceKey
        let isRetired = TrackID.retiredNames[key] != nil
        if libraryEnabled, settings.preferLibrary || isRetired, !libraryCopyFailed, let id = Self.copyID(of: track) {
            return id
        }
        if key == "nd" {
            return libraryEnabled ? track.id : nil
        }
        if isRetired {
            return settings.library != nil && track.kept != false ? track.id : nil
        }
        return TrackID.providers.contains(key) && enabledSources.contains(key) ? track.id : nil
    }

    /// The same before the server has said what it allows (`policy` nil): the track's own id, except that a retired
    /// provider's song may only use its library copy, since an older server would ask the provider for its own id.
    static func streamID(for track: Track, policy: StreamPolicy?, libraryCopyFailed: Bool) -> String? {
        if let policy {
            return policy.streamID(for: track, libraryCopyFailed: libraryCopyFailed)
        }
        guard TrackID.retiredNames[track.sourceKey] != nil else { return track.id }
        return libraryCopyFailed ? nil : copyID(of: track)
    }

    /// A kept song asks the server for its saved file before anything else (`?saved=`), then for its Navidrome copy:
    /// whatever its `nd_id` or whether the server's settings have answered yet. So does a song whose kept state is
    /// unknown (a session restored from before it was stored, a row the server didn't mark): the server answers
    /// from its own kept list, else plays the path. Not for a song the server says isn't kept, a library track (its
    /// own copy) or a placeholder, and not with "Play kept songs from your library" off, except for a retired
    /// provider's song, which only ever plays a saved copy (the server enforces the same).
    static func asksForSavedCopy(_ track: Track, policy: StreamPolicy?) -> Bool {
        guard !track.isPlaceholder, track.sourceKey != "nd", track.kept != false else { return false }
        guard let policy else { return true }
        return policy.settings.preferLibrary || TrackID.retiredNames[track.sourceKey] != nil
    }

    /// The stream id of `track`'s Navidrome copy, when it has one (a library track is its own).
    private static func copyID(of track: Track) -> String? {
        track.sourceKey == "nd" ? nil : track.libraryID.flatMap { TrackID.canonical("nd:" + $0) }
    }
}

/// How far a kept song's saved copies have been tried in one selection: each step is asked for at most once, in this
/// order, and never comes back.
enum SavedCopyStep: Sendable {
    /// `?saved=<id>`: the saved file, else the Navidrome copy, else the path.
    case file
    /// `?saved=<id>&file=0`: the file didn't play; the Navidrome copy, else the path.
    case library
    /// No query: the path alone (the provider, or for a retired provider's song nothing).
    case done
}

/// `POST /api/match`: the song a placeholder is (`{track, score, key, manual, cached}`).
struct MatchResult: Decodable, Sendable {
    let track: Track
    let key: String?

    private enum CodingKeys: String, CodingKey {
        case track, key
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        track = try container.decode(Track.self, forKey: .track)
        guard !track.isPlaceholder else {
            throw DecodingError.dataCorruptedError(forKey: .track, in: container,
                                                   debugDescription: "A match must be a playable track.")
        }
        key = try container.decodeIfPresent(String.self, forKey: .key)
    }
}

/// `GET /api/lyrics/<id>`: `{synced, plain, instrumental, words?, provider, offset_ms}` (`lyrics._display`, or
/// Navidrome's tags). `synced`, `plain` and `instrumental` are always there (null when absent), so an answer
/// without them is malformed rather than "no lyrics" (that is a 404). Word timing is not used.
struct LyricsAnswer: Decodable, Equatable, Sendable {
    let synced: String?
    let plain: String?
    let instrumental: Bool
    let provider: String?
    /// + = the lyrics come later.
    let offsetMilliseconds: Int

    init(synced: String?, plain: String?, instrumental: Bool = false, provider: String? = nil,
         offsetMilliseconds: Int = 0) {
        self.synced = synced
        self.plain = plain
        self.instrumental = instrumental
        self.provider = provider
        self.offsetMilliseconds = offsetMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case synced, plain, instrumental, provider
        case offsetMilliseconds = "offset_ms"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        for key in [CodingKeys.synced, .plain, .instrumental] where !container.contains(key) {
            throw DecodingError.keyNotFound(key, .init(codingPath: container.codingPath,
                                                       debugDescription: "Lyrics answers always carry \(key.stringValue)."))
        }
        synced = try container.decodeIfPresent(String.self, forKey: .synced).flatMap { $0.isEmpty ? nil : $0 }
        plain = try container.decodeIfPresent(String.self, forKey: .plain).flatMap { $0.isEmpty ? nil : $0 }
        instrumental = try container.decodeIfPresent(Bool.self, forKey: .instrumental) ?? false
        provider = try container.decodeIfPresent(String.self, forKey: .provider)
        offsetMilliseconds = try container.decodeIfPresent(Int.self, forKey: .offsetMilliseconds) ?? 0
    }
}

/// The `POST /api/listens` body (`listens.make_entry`, the web player's `L.listenReport`). The server keys a play
/// by id + `started_at`, so a later, longer report of the same play updates its entry.
struct ListenReport: Encodable, Equatable, Sendable {
    let track: Track
    /// Seconds actually listened, to a tenth.
    let played: Double
    /// Epoch seconds.
    let startedAt: Int
    let endedAt: Int
    let skipped: Bool
    /// Played from the Navidrome copy of a non-library track.
    let viaLibrary: Bool

    private enum CodingKeys: String, CodingKey {
        case id, title, channel, duration, artists, album, skipped, via
        case albumID = "album_id"
        case played = "played_s"
        case startedAt = "started_at"
        case endedAt = "ended_at"
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(track.id, forKey: .id)
        try container.encode(track.title, forKey: .title)
        try container.encode(track.artist, forKey: .channel)
        try container.encode(track.duration, forKey: .duration)
        if !track.artists.isEmpty {
            try container.encode(track.artists, forKey: .artists)
        }
        try container.encodeIfPresent(track.album, forKey: .album)
        try container.encodeIfPresent(track.albumID, forKey: .albumID)
        try container.encode(played, forKey: .played)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(endedAt, forKey: .endedAt)
        try container.encode(skipped, forKey: .skipped)
        if viaLibrary {
            try container.encode("nd", forKey: .via)
        }
    }
}
