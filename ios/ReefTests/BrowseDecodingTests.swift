import Foundation
import Testing
@testable import Reef

/// The typed models over the server's JSON: what decodes, what is dropped as unknown, what is refused.
struct BrowseDecodingTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    @Test func trackRouteMetadataDecodesAndInvalidRoutesAreDropped() throws {
        let track = try decode(Track.self, """
        {"id":"yt:NOMa56y_Was","title":"End of Line","channel":"Daft Punk","album":"TRON","album_id":"MPREb_abcdefgh",
         "artists":[{"name":"Daft Punk","id":"UC1234567890123456789012"},{"name":"Guest","id":"not-a-channel"}],
         "liked":true,"kept":true,"nd_id":"2PGZhk5H8jxvicb4rSB5wn","explicit":true,"source":"yt","thumb":"x"}
        """)
        #expect(track.id == "NOMa56y_Was")
        #expect(track.albumID == "MPREb_abcdefgh")
        #expect(track.artists == [ArtistCredit(name: "Daft Punk", id: "UC1234567890123456789012"),
                                  ArtistCredit(name: "Guest")])
        #expect(track.liked == true && track.kept == true && track.explicit)
        #expect(track.libraryID == "2PGZhk5H8jxvicb4rSB5wn")
        #expect(track.sourceKey == "yt")

        let odd = try decode(Track.self, #"{"id":"mc:1","album":"","album_id":"12345","nd_id":"a/b"}"#)
        #expect(odd.album == nil && odd.albumID == nil && odd.libraryID == nil)
    }

    @Test(arguments: [
        #"{"id":"mc:1","liked":"yes"}"#,
        #"{"id":"mc:1","kept":1}"#,
        #"{"id":"mc:1","artists":"Daft Punk"}"#,
        #"{"id":"mc:1","album_id":5}"#,
        #"{"id":"mc:1","explicit":"no"}"#,
    ])
    func trackFlagsOfAnotherTypeAreRefused(json: String) {
        #expect(throws: DecodingError.self) { try decode(Track.self, json) }
    }

    @Test func aTrackEncodesAsTheServerStoresIt() throws {
        let track = Track(id: "mc:7", title: "T", artist: "A", album: "Al", duration: 12, albumID: "MPREb_abcdefgh",
                          artists: [ArtistCredit(name: "A", id: "UC1234567890123456789012")], liked: true, kept: true,
                          libraryID: "x", explicit: true)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(track)) as? [String: Any])
        #expect(Set(object.keys) == ["id", "title", "channel", "album", "duration", "album_id", "artists", "explicit"])
        #expect(object["channel"] as? String == "A")
        #expect(try decode(Track.self, String(decoding: JSONEncoder().encode(track), as: UTF8.self)).id == "mc:7")
    }

    /// Home's own playback (Shuffle Liked) follows the server's rule: YouTube's and the library's songs as they are, a
    /// retired provider's only when saved, any other under its linked YouTube id or not at all.
    @Test func homePlaysLinkedYouTubeSongs() throws {
        let feed = try decode(HomeFeed.self, """
        {"shelves":[],"links":{"sp:1":"NOMa56y_Was","ap:2":"not a video","sc:3":"sp:4"}}
        """)
        let songs = ["dQw4w9WgXcQ", "sp:1", "ap:2", "sc:3", "nd:5", "mc:6", "mc:7", "sc:8"].map {
            Track(id: $0, title: "T", artist: "A", albumID: "MPREb_abcdefgh", kept: true, libraryID: "n")
        }
        let playable = feed.playable(songs) { ["mc:6", "sc:8"].contains($0.id) }
        #expect(playable.map(\.id) == ["dQw4w9WgXcQ", "NOMa56y_Was", "nd:5", "mc:6"])
        #expect(playable[1].title == "T" && playable[1].libraryID == nil && playable[1].kept == nil)
        // A server from before the links: its songs play as they always did.
        let older = try decode(HomeFeed.self, #"{"shelves":[]}"#)
        #expect(older.playable(songs) { _ in false } == songs)
    }

    /// What this server sends for Spotify's playlists passes the ids the app routes to.
    @Test func spotifyPlaylistsAndMoodsAreRoutable() throws {
        #expect(BrowseID.playlist("37i9dQZEVXbMDoHDwVN2tF") != nil)
        #expect(BrowseID.moodParams("spotify-pop") != nil)
    }

    @Test func theHomeFeedDecodesEveryKnownShelfKind() throws {
        let feed = try decode(HomeFeed.self, """
        {"generated_at":1,"stale":true,"source":"fallback","shelves":[
         {"id":"quick","title":"Quick picks","kind":"tracks","items":[{"id":"NOMa56y_Was","title":"a","channel":"b"}]},
         {"id":"mixed","title":"Mixed for you","kind":"seeds","items":[{"name":"Daft Punk","artist_id":null,
           "seed":{"id":"NOMa56y_Was","title":"a"},"with":["Justice"]}]},
         {"id":"top_artists","title":"Top","kind":"artists","items":[{"name":"X","id":"UC1234567890123456789012",
           "count":3,"cover_id":"mc:9"},{"name":"Y","id":null,"count":1,"cover_id":"bad id"}]},
         {"id":"ytm:x","title":"From YTM","kind":"cards","source":"ytmusic","items":[
           {"type":"album","id":"MPREb_abcdefgh","title":"Al","subtitle":"Album","thumb":"https://lh3.test/a"},
           {"type":"podcast","id":"zzz","title":"later"},
           {"type":"track","id":"NOMa56y_Was","title":"t","track":{"id":"NOMa56y_Was","title":"t"}}]},
         {"id":"charts","title":"Charts","kind":"tracks","items":[],"playlist_id":"PL4fGSI1pDJn6puJdseH2Rt9sMvt9E2M4i"},
         {"id":"moods","title":"Moods","kind":"moods","items":[{"label":"Chill","color":"#123","query":"Chill",
           "ids":[],"params":"ggMPOg1uX1JOQWZFeDByc2Jm","art":null},{"label":"Rock","query":"rock","params":null}]},
         {"id":"later","title":"Later","kind":"podcasts","items":[{"anything":1}]}]}
        """)
        #expect(feed.stale)
        #expect(feed.shelves.map(\.id) == ["quick", "mixed", "top_artists", "ytm:x", "charts", "moods"])
        guard case .cards(let cards) = feed.shelves[3].content else { Issue.record("cards"); return }
        #expect(cards.map(\.id) == ["MPREb_abcdefgh", "NOMa56y_Was"])
        #expect(cards[0].route == .album("MPREb_abcdefgh"))
        #expect(cards[1].route == nil && cards[1].track?.id == "NOMa56y_Was")
        #expect(feed.shelves[4].playlistID == "PL4fGSI1pDJn6puJdseH2Rt9sMvt9E2M4i")
        guard case .artists(let artists) = feed.shelves[2].content else { Issue.record("artists"); return }
        #expect(artists[0].id == "UC1234567890123456789012" && artists[0].coverTrackID == "mc:9")
        #expect(artists[1].id == nil && artists[1].coverTrackID == nil)
        guard case .moods(let tiles) = feed.shelves[5].content else { Issue.record("moods"); return }
        #expect(tiles[0].route == .mood(params: "ggMPOg1uX1JOQWZFeDByc2Jm", title: "Chill"))
        #expect(tiles[1].route == .search("rock"))
        guard case .seeds(let seeds) = feed.shelves[1].content else { Issue.record("seeds"); return }
        #expect(seeds[0].hasRadio && seeds[0].with == ["Justice"])
    }

    @Test(arguments: [
        // A known card with a bad id, a known kind with malformed items, a missing kind.
        #"{"shelves":[{"id":"x","title":"x","kind":"cards","items":[{"type":"album","id":"UCnotanalbum"}]}]}"#,
        #"{"shelves":[{"id":"x","title":"x","kind":"tracks","items":[{"id":"bad"}]}]}"#,
        #"{"shelves":[{"id":"x","title":"x","kind":"seeds","items":[{"name":"n"}]}]}"#,
        #"{"shelves":[{"id":"x","title":"x","items":[]}]}"#,
        #"{"shelves":{}}"#,
        #"[]"#,
    ])
    func aMalformedHomeFeedIsRefused(json: String) {
        #expect(throws: DecodingError.self) { try decode(HomeFeed.self, json) }
    }

    @Test func pagesDecode() throws {
        let album = try decode(AlbumPage.self, """
        {"id":"MPREb_abcdefgh","title":"Discovery","artist":"Daft Punk","artists":[{"name":"Daft Punk",
         "id":"UC1234567890123456789012"}],"year":"2001","thumb":"https://lh3.test/x","track_count":1,"duration":60,
         "audio_playlist_id":null,"description":null,"tracks":[{"id":"NOMa56y_Was","title":"One More Time",
         "track_number":1}],"blocked":false}
        """)
        #expect(album.tracks.map(\.id) == ["NOMa56y_Was"] && album.year == "2001")

        let artist = try decode(ArtistPage.self, """
        {"id":"UC1234567890123456789012","channel_id":"UC1234567890123456789012","name":"Daft Punk","thumb":null,
         "songs":[{"id":"NOMa56y_Was"}],"songs_playlist_id":"OLAK5uy_abcdefghij","albums":[{"id":"MPREb_abcdefgh",
         "title":"Discovery","year":"2001","thumb":null,"type":"Album"}],"singles":[],"videos":[],
         "related":[{"id":"UC1234567890123456789099","name":"Justice","thumb":null}],"blocked":true}
        """)
        #expect(artist.blocked && artist.songsPlaylistID == "OLAK5uy_abcdefghij")
        #expect(artist.albums[0].card.route == .album("MPREb_abcdefgh"))
        #expect(artist.related[0].card.route == .artist("UC1234567890123456789099"))

        let mix = try decode(RemotePlaylistPage.self, #"{"id":"RDabcdefghijkl","title":null,"author":null,"thumb":null,"tracks":[]}"#)
        #expect(mix.title == nil && mix.tracks.isEmpty)

        let mood = try decode(MoodPage.self, #"{"title":"Chill","playlists":[{"id":"RDCLAK5uy_abcdef","title":"P","subtitle":null,"thumb":null}]}"#)
        #expect(mood.playlists[0].route == .remotePlaylist("RDCLAK5uy_abcdef"))

        #expect(throws: DecodingError.self) {
            try decode(ArtistPage.self, #"{"id":"UC1","name":"x","albums":[{"id":"notalbum","title":"x"}]}"#)
        }
        #expect(throws: DecodingError.self) { try decode(AlbumPage.self, #"{"id":"MPREb_abcdefgh","title":"x"}"#) }
    }

    @Test func sourcesAndSearchGroupsDecode() throws {
        let sources = try decode([SourceInfo].self, """
        [{"key":"yt","name":"YouTube","can_keep":true,"codec_label":"AAC","default":false},
         {"key":"mc","name":"Monochrome","can_keep":true,"codec_label":"FLAC","default":true},
         {"key":"nd","name":"Navidrome","can_keep":false,"codec_label":"","default":false}]
        """)
        #expect(sources.map(\.key) == ["yt", "mc", "nd"])
        #expect(sources.first(where: \.isDefault)?.key == "mc" && !sources[2].canKeep)
        #expect(throws: DecodingError.self) { try decode([SourceInfo].self, #"[{"key":"zz","name":"x"}]"#) }

        // A source only a newer server has is skipped; anything wrong with a known one, or a bad key, still fails.
        let rows = try decode([SourceRow].self, """
        [{"key":"yt","name":"YouTube","can_keep":true,"default":true},
         {"key":"js","name":"JioSaavn","can_keep":true,"codec_label":"AAC","default":false},
         {"key":"zz","name":"Future","can_keep":"maybe"}]
        """)
        #expect(rows.compactMap(\.known) == [SourceInfo(key: "yt", name: "YouTube", canKeep: true, isDefault: true),
                                              SourceInfo(key: "js", name: "JioSaavn", canKeep: true, isDefault: false)])
        for bad in [#"[{"key":"js","name":"JioSaavn","can_keep":"yes"}]"#, #"[{"key":"js","name":5}]"#,
                    #"[{"key":"ZZ","name":"x"}]"#, #"[{"key":"zzz","name":"x"}]"#, #"[{"key":5}]"#, #"[{"name":"x"}]"#] {
            #expect(throws: DecodingError.self, "\(bad)") { try decode([SourceRow].self, bad) }
        }

        let all = try decode(SearchAllResults.self, """
        {"top":{"type":"track","track":{"id":"NOMa56y_Was","title":"t"}},"songs":[{"id":"NOMa56y_Was"}],"videos":[],
         "albums":[],"artists":[{"type":"artist","id":"UC1234567890123456789012","title":"A","subtitle":"Artist",
         "thumb":null}],"playlists":[],"fallback":true}
        """)
        #expect(all.top?.track?.id == "NOMa56y_Was" && all.fallback && all.artists.count == 1)
        let groups = #""songs":[],"videos":[],"albums":[],"artists":[],"playlists":[]"#
        let unknownTop = try decode(SearchAllResults.self, #"{"top":{"type":"episode","id":"x"},"# + groups + "}")
        #expect(unknownTop.top == nil && unknownTop.isEmpty)
        // The server's empty answer (no query) and its fallback (songs only, the other groups empty).
        let empty = try decode(SearchAllResults.self, #"{"top":null,"# + groups + "}")
        #expect(empty.isEmpty && !empty.fallback)
        let fallback = try decode(SearchAllResults.self, """
        {"top":null,"songs":[{"id":"NOMa56y_Was"}],"videos":[],"albums":[],"artists":[],"playlists":[],"fallback":true}
        """)
        #expect(fallback.fallback && fallback.songs.count == 1 && fallback.albums.isEmpty)
        #expect(throws: DecodingError.self) {
            try decode(SearchAllResults.self, #"{"top":{"type":"album","id":"nope"},"# + groups + "}")
        }
        // Not a search answer: every group is required, as an array.
        var malformed = ["{}", #"{"top":null}"#, #"{"top":null,"songs":[]}"#]
        for group in ["songs", "videos", "albums", "artists", "playlists"] {
            let others = ["songs", "videos", "albums", "artists", "playlists"].filter { $0 != group }
                .map { #""\#($0)":[]"# }.joined(separator: ",")
            malformed.append(#"{"top":null,"# + others + "}")
            malformed.append(#"{"top":null,"# + others + #","\#(group)":null}"#)
            malformed.append(#"{"top":null,"# + others + #","\#(group)":{}}"#)
            malformed.append(#"{"top":null,"# + others + #","\#(group)":"x"}"#)
        }
        for body in malformed {
            #expect(throws: DecodingError.self, "\(body)") { try decode(SearchAllResults.self, body) }
        }
    }

    @Test func linksDecodeAndOnlyYouTubeLinksAreSentToTheServer() throws {
        let link = try decode(LinkResult.self, #"{"kind":"playlist","title":"Mix","tracks":[{"id":"NOMa56y_Was"}]}"#)
        #expect(link.kind == .playlist && link.title == "Mix" && link.tracks.count == 1)
        #expect(throws: DecodingError.self) { try decode(LinkResult.self, #"{"kind":"channel","tracks":[]}"#) }

        for text in ["https://youtu.be/NOMa56y_Was", "music.youtube.com/watch?v=NOMa56y_Was",
                     "https://www.youtube.com/playlist?list=PL123456789012", " http://m.youtube.com/shorts/x "] {
            #expect(LinkResult.isSupportedLink(text), "\(text)")
        }
        for text in ["daft punk", "https://example.com/watch?v=x", "youtube.com is great", "ftp://youtube.com/x"] {
            #expect(!LinkResult.isSupportedLink(text), "\(text)")
        }
    }

    @Test func libraryModelsDecode() throws {
        let rows = try decode([PlaylistSummary].self, """
        [{"id":"a1b2c3d4","name":"Road","description":"","pinned":false,"count":2,"duration":300,
          "cover_id":"NOMa56y_Was","unmatched":1,"created_at":1,"updated_at":2}]
        """)
        #expect(rows == [PlaylistSummary(id: "a1b2c3d4", name: "Road", count: 2, duration: 300,
                                         coverTrackID: "NOMa56y_Was", unmatched: 1)])
        #expect(throws: DecodingError.self) { try decode([PlaylistSummary].self, #"[{"id":"ABC","name":"x"}]"#) }

        let detail = try decode(PlaylistDetail.self, """
        {"id":"a1b2c3d4","name":"Road","tracks":[{"id":"pq:0123abcd","q":true,"title":"Unmatched","artist":"X",
         "channel":"X","duration":100},{"id":"nd:1","title":"Kept"}]}
        """)
        #expect(detail.tracks.map(\.isPlaceholder) == [true, false])
        #expect(detail.summary.coverTrackID == "nd:1" && detail.summary.unmatched == 1)

        let jobs = try decode([KeepJob].self, """
        [{"id":"ab12cd34","video_id":"mc:5","source":"mc","title":"T","channel":"C","status":"downloading",
          "percent":140,"error":null,"hint":null},
         {"id":"x","video_id":"NOMa56y_Was","title":"T","status":"error","error":"Bot check","hint":"Try mobile data"},
         {"id":"y","video_id":"NOMa56y_Was","status":"paused"}]
        """)
        #expect(jobs[0].status == .downloading && jobs[0].percent == 100 && jobs[0].status.isActive)
        #expect(jobs[1].status == .failed && jobs[1].hint == "Try mobile data" && !jobs[1].status.isActive)
        #expect(jobs[2].status == .other("paused"))
        #expect(throws: DecodingError.self) { try decode([KeepJob].self, #"[{"id":"x","video_id":"bad","status":"done"}]"#) }

        let recent = try decode([RecentAlbum].self, """
        [{"id":"al-1","name":"A","artist":"B","cover":"al-1","year":2020,"songCount":3},
         {"id":"al-2","name":"C","artist":"D","cover":null,"year":0}]
        """)
        #expect(recent[0].cover == "al-1" && recent[1].cover == nil && recent[1].year == nil)
    }
}
