import Foundation

/// The settings playback depends on, from `GET /api/settings` (`{values: {...}, schema: [...]}`). Only these
/// values are read, and each must be there as a bool (the server always sends them): an answer without them leaves
/// the policy unknown instead of assuming defaults. Settings are the server's: the app never changes them.
struct PlaybackSettings: Decodable, Equatable, Sendable {
    /// "Play kept songs from your library" (`prefer_library`, on unless set off).
    let preferLibrary: Bool
    /// "Personalise YouTube Music" (`yt_personalize`, off unless set on).
    let personalize: Bool
    /// YouTube Music itself (`ytmusic`); personalisation reports go nowhere without it.
    let ytMusic: Bool

    init(preferLibrary: Bool, personalize: Bool, ytMusic: Bool) {
        self.preferLibrary = preferLibrary
        self.personalize = personalize
        self.ytMusic = ytMusic
    }

    private enum CodingKeys: String, CodingKey {
        case values
    }

    private enum ValueKeys: String, CodingKey {
        case preferLibrary = "prefer_library"
        case personalize = "yt_personalize"
        case ytMusic = "ytmusic"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
            .nestedContainer(keyedBy: ValueKeys.self, forKey: .values)
        preferLibrary = try values.decode(Bool.self, forKey: .preferLibrary)
        personalize = try values.decode(Bool.self, forKey: .personalize)
        ytMusic = try values.decode(Bool.self, forKey: .ytMusic)
    }
}

/// What a server allows the player to do, known once `/api/sources` and `/api/settings` both answered.
struct StreamPolicy: Equatable, Sendable {
    /// The sources enabled on the server (`yt`, `mc`, `nd`, `js`, …) that this app knows.
    let enabledSources: Set<String>
    let settings: PlaybackSettings

    /// The library source (`nd`) is enabled on the server.
    var libraryEnabled: Bool { enabledSources.contains("nd") }

    /// Kept tracks stream their Navidrome copy (`nd_id`), like the web player's `L.streamId`.
    var usesLibraryCopies: Bool { libraryEnabled && settings.preferLibrary }

    /// Plays and progress of YouTube tracks are reported for personalisation (both settings on).
    var reportsPersonalization: Bool { settings.personalize && settings.ytMusic }

    /// The id to stream for `track`: its library copy when allowed and that copy hasn't failed for this
    /// selection, else the track's own canonical id while its source is enabled; nil when neither may be used.
    func streamID(for track: Track, libraryCopyFailed: Bool) -> String? {
        if usesLibraryCopies, !libraryCopyFailed, track.sourceKey != "nd", let copy = track.libraryID,
           let id = TrackID.canonical("nd:" + copy) {
            return id
        }
        return enabledSources.contains(track.sourceKey) ? track.id : nil
    }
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
