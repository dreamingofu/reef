import Foundation
import Testing
@testable import Reef

struct TrackDecodingTests {
    private func decode(_ json: String) throws -> Track {
        try JSONDecoder().decode(Track.self, from: Data(json.utf8))
    }

    @Test(arguments: [
        ("NOMa56y_Was", "NOMa56y_Was"),
        ("yt:NOMa56y_Was", "NOMa56y_Was"),
        ("nd:2PGZhk5H8jxvicb4rSB5wn", "nd:2PGZhk5H8jxvicb4rSB5wn"),
        ("mc:12345", "mc:12345"),
        ("nd:al.b-c_1", "nd:al.b-c_1"),
        ("js:rjkrTnma", "js:rjkrTnma"),
        ("js:Ab_9-xYz", "js:Ab_9-xYz"),
        ("pq:0123abcd", "pq:0123abcd"),
    ])
    func canonicalIdsDecode(raw: String, canonical: String) throws {
        #expect(try decode(#"{"id":"\#(raw)","title":"t","channel":"c"}"#).id == canonical)
    }

    @Test(arguments: [
        "",
        "not a canonical id",
        "short",
        "NOMa56y_Was1",
        "zz:abc",
        "ab:abc",
        "JS:rjkrTnma",
        "js:",
        "js:a b",
        "nd:",
        "nd:a/b",
        "mc:" + String(repeating: "x", count: 129),
        "pq:XYZ",
        "pq:0123ABCD",
        "pq:12345",
    ])
    func malformedIdsAreRejected(raw: String) {
        #expect(throws: DecodingError.self) {
            try decode(#"{"id":"\#(raw)","title":"t"}"#)
        }
    }

    /// `store.KEYS`: Reef's own three keys, unchanged, plus every key the server's source catalog declares.
    @Test func everyDeclaredSourceKeyRoundTrips() throws {
        #expect(TrackID.sourceKeys == ["yt", "mc", "nd", "js", "sc", "sp", "ap", "bg", "ml", "gn", "am", "dz", "qb", "td"])
        for key in TrackID.sourceKeys where key != "yt" {
            let id = "\(key):Native_1.x-2"
            #expect(TrackID.canonical(id) == id, "\(key)")
            #expect(TrackID.sourceKey(id) == key)
            #expect(try decode(#"{"id":"\#(id)","title":"t"}"#).sourceKey == key)
        }
        #expect(TrackID.canonical("NOMa56y_Was") == "NOMa56y_Was" && TrackID.canonical("yt:NOMa56y_Was") == "NOMa56y_Was")
    }

    @Test(arguments: [
        #"{"id":5}"#,
        #"{"title":"no id"}"#,
        #"{"id":"NOMa56y_Was","duration":{"s":1}}"#,
        #"{"id":"NOMa56y_Was","duration":"157"}"#,
        #"{"id":"NOMa56y_Was","duration":true}"#,
        #"{"id":"NOMa56y_Was","duration":-1}"#,
        #"{"id":"NOMa56y_Was","title":7}"#,
        #"{"id":"NOMa56y_Was","channel":["a"]}"#,
        #"{"id":"NOMa56y_Was","album":{}}"#,
    ])
    func wrongFieldTypesAreRejected(json: String) {
        #expect(throws: DecodingError.self) {
            try decode(json)
        }
    }

    @Test func missingAndNullOptionalFieldsAreUnknown() throws {
        let track = try decode(#"{"id":"nd:9","title":null,"album":null,"duration":null}"#)
        #expect(track == Track(id: "nd:9", title: "", artist: ""))
        #expect(try decode(#"{"id":"nd:9","duration":0}"#).duration == nil)
    }

    @Test func aMalformedRowFailsTheWholeList() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([Track].self, from: Data(#"[{"id":"nd:1"},{"id":""}]"#.utf8))
        }
    }
}
