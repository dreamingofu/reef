#if DEBUG
import UIKit

/// The canned library behind `FixtureServer`: realistic shelves, pages and ids in the server's own shapes.
enum Fixtures {
    static let albumID = "MPREfixturealbum01"
    static let artistID = "UCfixtureartist000000001"
    static let relatedArtistID = "UCfixtureartist000000002"
    static let remotePlaylistID = "PLfixtureplaylist01"
    static let chartsPlaylistID = "PLfixturecharts0001"
    static let moodParams = "fixturemoodparams01"
    static let roadTripID = "a1b2c3d4"

    private static let band = [ArtistCredit(name: "Fixture Band", id: artistID)]

    static let searchSongs = [
        Track(id: "fixAAAAAAA1", title: "Fixture Tide", artist: "Fixture Band", album: "Fixture Deep", duration: 181,
              albumID: albumID, artists: band),
        Track(id: "fixAAAAAAA2", title: "Fixture Current", artist: "Fixture Band", album: "Fixture Deep",
              duration: 200, albumID: albumID, artists: band),
        Track(id: "fixAAAAAAA3",
              title: "Fixture Undertow (An Extremely Long Extended Version Title That Has To Wrap On Small Phones)",
              artist: "Fixture Band featuring A Very Long List Of Guest Artists", duration: 412, artists: band),
    ]
    /// `/api/search/lyrics`: one song the ordinary search finds too (the client leaves it out), one only its words do.
    static let lyricsMatches = [
        searchSongs[0],
        Track(id: "fixLYRIC001", title: "Fixture Remembered Words", artist: "Fixture Choir", duration: 199),
    ]
    static let monochromeSongs = [
        Track(id: "mc:42", title: "Fixture Lossless", artist: "Fixture Trio", album: "Deep", duration: 240),
    ]
    static let librarySongs = [
        Track(id: "nd:fixnd1", title: "Library Fixture", artist: "Library Artist", duration: 222),
    ]
    static let jioSaavnSongs = [
        Track(id: "js:fixJS001", title: "Fixture Saavn", artist: "Fixture Singer", duration: 205),
    ]
    /// One song per catalog source (`sp`, `ap`, `bg`, `ml`, `gn`): metadata only, played as a matched recording.
    static let catalogSongs: [String: [Track]] = [
        "sp": [
            Track(id: "sp:4PTG3Z6ehGkBFwjybzWkR8", title: "Fixture Spotify Song", artist: "Fixture Band", duration: 201),
            Track(id: "sp:3n3Ppam7vgaVa1iaRUc9Lp",
                  title: "Fixture Catalog Song With An Unusually Long Title That Has To Wrap Below The Artwork",
                  artist: "Fixture Band featuring A Very Long List Of Guest Artists", duration: 233),
        ],
        "ap": [Track(id: "ap:1440857781", title: "Fixture Apple Song", artist: "Fixture Band", duration: 202)],
        "bg": [Track(id: "bg:6101234", title: "Fixture Bugs Song", artist: "Fixture Band", duration: 203)],
        "ml": [Track(id: "ml:36101234", title: "Fixture Melon Song", artist: "Fixture Band", duration: 204)],
        "gn": [Track(id: "gn:98761234", title: "Fixture Genie Song", artist: "Fixture Band", duration: 205)],
    ]
    static let videos = [
        Track(id: "fixVIDEO001", title: "Fixture Tide (Live Video)", artist: "Fixture Band", duration: 260),
    ]
    static let albumTracks = [
        Track(id: "fixALBUM001", title: "Deep One", artist: "Fixture Band", album: "Fixture Deep", duration: 190,
              albumID: albumID, artists: band),
        Track(id: "fixALBUM002", title: "Deep Two", artist: "Fixture Band", album: "Fixture Deep", duration: 205,
              albumID: albumID, artists: band),
        Track(id: "fixALBUM003", title: "Deep Three", artist: "Fixture Band", album: "Fixture Deep", duration: 176,
              albumID: albumID, artists: band),
    ]
    static let remoteTracks = [
        Track(id: "fixWAVE0001", title: "Wave One", artist: "Reef Fixtures", duration: 210),
        Track(id: "fixWAVE0002", title: "Wave Two", artist: "Reef Fixtures", duration: 230),
    ]
    static let radio = [
        Track(id: "fixAAAAAAA1", title: "Fixture Tide", artist: "Fixture Band", duration: 181, artists: band),
        Track(id: "fixRADIO001", title: "Radio Drift", artist: "Fixture Trio", duration: 199),
        Track(id: "fixRADIO002", title: "Radio Shore", artist: "Fixture Trio", duration: 214),
    ]
    static let kept = [
        Track(id: "fixKEPT0001", title: "Kept Fixture", artist: "Library Artist", duration: 150),
    ]
    static let likes = [
        Track(id: "fixLIKE0001", title: "Liked Fixture", artist: "Library Artist", duration: 170),
    ]
    static let replays = [
        Track(id: "fixREPLAY01", title: "Fixture Encore", artist: "Fixture Trio", duration: 188),
        Track(id: "fixREPLAY02", title: "Fixture Refrain", artist: "Fixture Choir", duration: 207),
        Track(id: "fixREPLAY03", title: "Fixture Chorus", artist: "Fixture Trio", duration: 176),
        Track(id: "fixREPLAY04", title: "Fixture Bridge", artist: "Library Artist", duration: 231),
    ]
    static let olderFavorites = [
        Track(id: "fixOLDER001", title: "Fixture Low Tide", artist: "Fixture Choir", duration: 203),
        Track(id: "fixOLDER002", title: "Fixture Harbor", artist: "Fixture Trio", duration: 219),
    ]
    /// The play log, newest first: one song twice, one by a hidden artist and one marked "Not interested".
    static let listens: [Track] = {
        let titles = ["Night Ferry", "Salt Air", "Lanterns", "Slow Current", "Driftwood", "Pier Lights", "Undertone",
                      "Breakers", "Cold Harbor", "Last Boat"]
        var songs = titles.enumerated().map { index, title in
            Track(id: "fixHEARD" + String(format: "%03d", index + 1), title: title,
                  artist: index.isMultiple(of: 2) ? "Fixture Trio" : "Fixture Choir", duration: 200)
        }
        songs[0] = Track(id: "fixHEARD001", title: "Night Ferry", artist: "Fixture Band", album: "Fixture Deep",
                         duration: 200, albumID: albumID, artists: band)
        songs.insert(Track(id: "fixHIDDEN01", title: "Hidden Song", artist: "Fixture Hidden", duration: 200), at: 1)
        songs.insert(Track(id: "fixNOTFOR01", title: "Not For Me", artist: "Fixture Trio", duration: 200), at: 2)
        songs.insert(songs[0], at: 4)
        return songs
    }()
    static var hiddenArtists: [[String: Any]] {
        [["id": NSNull(), "name": "Fixture Hidden", "at": 1_761_000_000]]
    }
    static var dislikes: [[String: Any]] {
        [["id": "fixNOTFOR01", "title": "Not For Me", "channel": "Fixture Trio", "at": 1_761_000_000, "until": 4_102_444_800]]
    }
    static let importedID = "b2c3d4e5"
    /// Import placeholders: the first matches (`matched`), the second is found nowhere (404).
    static let placeholders = [
        Track(id: "pq:0123abcd", title: "Fixture Import Match", artist: "Fixture Band", duration: 201,
              matchKey: "fixture band - fixture import match"),
        Track(id: "pq:fedcba98", title: "Fixture Missing", artist: "Nobody", duration: 99),
    ]
    static let matched = Track(id: "fixMATCH001", title: "Fixture Import Match", artist: "Fixture Band",
                               album: "Fixture Deep", duration: 201, albumID: albumID, artists: band)
    static let playlists = [
        FixtureServer.Playlist(id: roadTripID, name: "Road Trip", tracks: [searchSongs[0], searchSongs[1], kept[0]]),
        FixtureServer.Playlist(id: importedID, name: "Imported Mix",
                               tracks: [placeholders[0], searchSongs[2], placeholders[1]]),
    ]

    /// Lyrics by track id: synced, plain, instrumental; anything else has none (404).
    static func lyrics(for id: String) -> [String: Any]? {
        switch id {
        case searchSongs[0].id:
            ["synced": "[00:00.50]First fixture line\n[00:03.00]Second fixture line\n[00:06.00]Third fixture line",
             "plain": "First fixture line\nSecond fixture line\nThird fixture line", "instrumental": false,
             "provider": "lrclib", "offset_ms": 0]
        case searchSongs[1].id:
            ["synced": NSNull(), "plain": "Plain fixture words\nOn two lines", "instrumental": false,
             "provider": "lrclib", "offset_ms": 0]
        case albumTracks[2].id:
            // Longer than a screen: scrolling away from the line being sung, and back to it.
            ["synced": (1...40).map { String(format: "[%02d:%02d.00]Deep line %d", $0 * 4 / 60, $0 * 4 % 60, $0) }
                .joined(separator: "\n"),
             "plain": NSNull(), "instrumental": false, "provider": "lrclib", "offset_ms": 0]
        case albumTracks[0].id:
            ["synced": NSNull(), "plain": NSNull(), "instrumental": true, "provider": "lrclib", "offset_ms": 0]
        default:
            nil
        }
    }

    /// Service connections at launch on a direct (`reef-direct-v1`) server: TIDAL ready to sign in, the other three
    /// waiting for provider access set up on the server (`FixtureServer.connectionRow`).
    static let connectionStates: [String: String] = [
        "am": "unavailable", "dz": "unavailable", "qb": "unavailable", "td": "not_connected",
    ]

    static var sources: [[String: Any]] {
        [
            ["key": "yt", "name": "YouTube", "can_keep": true, "codec_label": "AAC", "default": true],
            ["key": "sc", "name": "SoundCloud", "can_keep": false, "codec_label": "AAC", "default": false],
            catalogSource("sp", "Spotify"), catalogSource("ap", "Apple Music"),
        ] + allSourcesRows
    }

    /// A catalog source's row, as `sources/*_catalog.py` describe it.
    static func catalogSource(_ key: String, _ name: String) -> [String: Any] {
        ["key": key, "name": name, "can_keep": false, "codec_label": "", "catalog_only": true, "playback": "matched",
         "default": false]
    }

    static var albumCard: [String: Any] {
        [
            "type": "album", "id": albumID, "title": "Fixture Deep", "subtitle": "Album · Fixture Band · 2024",
            "thumb": "https://fixture.invalid/album.jpg", "artists": [["name": "Fixture Band", "id": artistID]],
            "year": "2024", "kind": "Album",
        ]
    }
    static var artistCard: [String: Any] {
        [
            "type": "artist", "id": artistID, "title": "Fixture Band", "subtitle": "Artist",
            "thumb": "https://fixture.invalid/artist.jpg",
        ]
    }
    static var playlistCard: [String: Any] {
        [
            "type": "playlist", "id": remotePlaylistID, "title": "Fixture Waves", "subtitle": "Playlist · Reef Fixtures",
            "thumb": "https://fixture.invalid/playlist.jpg",
        ]
    }

    /// `own`: the listener's shelves too, not only the provider's charts, moods and playlists.
    static func home(quick: [[String: Any]], replays: [[String: Any]], older: [[String: Any]], liked: [[String: Any]],
                     charts: [[String: Any]], own: Bool = true) -> [String: Any] {
        let provided = providerShelves(charts: charts)
        let shelves = own ? ownShelves(quick: quick, replays: replays, older: older, liked: liked) + provided : provided
        return ["generated_at": 1_761_000_000, "stale": false, "source": "fresh", "shelves": shelves]
    }

    private static func ownShelves(quick: [[String: Any]], replays: [[String: Any]], older: [[String: Any]],
                                   liked: [[String: Any]]) -> [[String: Any]] {
        var shelves: [[String: Any]] = [
            ["id": "quick", "title": "Quick picks", "kind": "tracks", "items": quick],
            ["id": "on_repeat", "title": "On repeat", "kind": "tracks", "items": replays],
            ["id": "mixed", "title": "Mixed for you", "kind": "seeds", "items": [
                ["name": "Fixture Band", "artist_id": artistID, "seed": quick[0], "with": ["Fixture Trio"]],
                ["name": "Fixture Choir", "artist_id": NSNull(), "seed": replays[1], "with": ["Fixture Trio", "Fixture Band"]],
                ["name": "Library Artist", "artist_id": NSNull(), "seed": replays[3], "with": ["Fixture Choir"]],
                ["name": "Fixture Trio", "artist_id": relatedArtistID, "seed": replays[0],
                 "with": ["Fixture Choir", "Fixture Band", "Library Artist"]],
            ]],
            ["id": "jump_back", "title": "Jump back in", "kind": "tracks", "items": older],
        ]
        if !liked.isEmpty {
            shelves.append(["id": "liked", "title": "Liked songs", "kind": "tracks", "items": liked])
        }
        shelves.append(
            ["id": "top_artists", "title": "Your top artists", "kind": "artists", "items": [
                ["name": "Fixture Band", "id": artistID, "count": 12, "cover_id": "fixAAAAAAA1"],
                ["name": "Library Artist", "id": NSNull(), "count": 1, "cover_id": "fixKEPT0001"],
            ]])
        return shelves
    }

    /// What Home leaves to Search, and a shelf kind no app knows yet.
    private static func providerShelves(charts: [[String: Any]]) -> [[String: Any]] {
        [
            ["id": "ytm:new-releases", "title": "New releases", "kind": "cards", "source": "ytmusic", "items": [
                albumCard, playlistCard, artistCard,
                ["type": "track", "id": "fixWAVE0001", "title": "Wave One", "subtitle": "Reef Fixtures",
                 "thumb": "https://fixture.invalid/wave.jpg", "track": charts[0]],
                ["type": "podcast", "id": "future-kind", "title": "Not known yet"],
            ]],
            ["id": "charts", "title": "Charts", "kind": "tracks", "items": charts, "country": "ZZ",
             "name": "Top 100 Songs", "section": "Songs", "playlist_id": chartsPlaylistID],
            ["id": "moods", "title": "Moods & genres", "kind": "moods", "items": [
                ["label": "Chill", "color": "#2a9d8f", "query": "Chill", "ids": [], "params": moodParams,
                 "art": "https://fixture.invalid/chill.jpg"],
                ["label": "Workout", "color": "#e76f51", "query": "workout", "ids": [], "params": NSNull(),
                 "art": NSNull()],
            ]],
            ["id": "future", "title": "A shelf kind from a newer server", "kind": "podcasts", "items": []],
        ]
    }

    static func album(tracks: [[String: Any]]) -> [String: Any] {
        ["id": albumID, "title": "Fixture Deep", "artist": "Fixture Band",
         "artists": [["name": "Fixture Band", "id": artistID]], "year": "2024",
         "thumb": "https://fixture.invalid/album.jpg", "track_count": tracks.count, "duration": 571,
         "audio_playlist_id": NSNull(), "description": NSNull(), "tracks": tracks, "blocked": false]
    }

    static func artist(songs: [[String: Any]], videos: [[String: Any]]) -> [String: Any] {
        ["id": artistID, "channel_id": artistID, "name": "Fixture Band", "thumb": "https://fixture.invalid/artist.jpg",
         "description": "A band that only plays in tests.", "songs": songs, "songs_playlist_id": remotePlaylistID,
         "albums": [["id": albumID, "title": "Fixture Deep", "year": "2024", "thumb": "https://fixture.invalid/album.jpg",
                     "type": "Album"]],
         "singles": [], "videos": videos,
         "related": [["id": relatedArtistID, "name": "Fixture Trio", "thumb": "https://fixture.invalid/trio.jpg"]],
         "subscribers": NSNull(), "monthly_listeners": NSNull(), "radio_id": NSNull(), "shuffle_id": NSNull(),
         "blocked": false]
    }

    static var recentAlbums: [[String: Any]] {
        [
            ["id": "al-1", "name": "Library Album", "artist": "Library Artist", "cover": "al-1", "year": 2023,
             "songCount": 10],
            ["id": "al-2", "name": "Older Library Album", "artist": "Fixture Trio", "cover": NSNull(), "year": NSNull(),
             "songCount": 8],
        ]
    }

    /// Off beside Spotify's fixture art: those tests race it against a server cover that is there at once.
    static let drawsCovers = !ProcessInfo.processInfo.arguments.contains(LaunchConfiguration.spotifyArtworkArgument)

    /// A drawn cover, the same one every time for the same name: two shapes on a colour, so pages can be told apart and
    /// take a colour from it. Never near the crimson, blue and orange of `SpotifyArtworkFixtures`.
    static func cover(for name: String) -> Data {
        let palettes: [(UInt32, UInt32, UInt32)] = [
            (0x2F6F73, 0xD9C7A3, 0x163B45), (0x6B3E75, 0xE3B8C4, 0x2B1B3D), (0x7A7440, 0xE8E1C4, 0x35361F),
            (0x4F6D8C, 0xC9D6DF, 0x22303F), (0x8A5A44, 0xE9CDB5, 0x3A2620), (0x4B7F52, 0xDCE5C9, 0x1E3A2A),
            (0x8E6C8A, 0xF0DDE6, 0x3C2A46), (0x5C5F66, 0xD5D3CE, 0x24262B),
        ]
        // Not `hashValue`, which changes with every launch.
        let seed = name.unicodeScalars.reduce(UInt32(7)) { $0 &* 31 &+ $1.value }
        func color(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let palette = palettes[Int(seed % UInt32(palettes.count))]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let side: CGFloat = 320
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            color(palette.0).setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            color(palette.2).setFill()
            UIBezierPath(rect: CGRect(x: 0, y: side * 0.62, width: side, height: side * 0.38)).fill()
            color(palette.1).setFill()
            let shift = CGFloat(seed / 8 % 5) * side * 0.1
            UIBezierPath(ovalIn: CGRect(x: side * 0.22 + shift * 0.5, y: side * 0.24, width: side * 0.44,
                                        height: side * 0.44)).fill()
        }
    }

    /// A 1×1 PNG, for tests that only need some image.
    static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==") ?? Data()
}
#endif
