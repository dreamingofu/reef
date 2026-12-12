/// Reef's track id grammar, as `store.track_id` and `playlists.PLACEHOLDER_ID` define it on the server.
enum TrackID {
    /// Source keys a stored track id may carry, `store.KEYS`: also sources that are switched off right now and the
    /// providers Reef retired, never any other two letters.
    static let sourceKeys: Set<String> = [
        "yt", "mc", "nd", "js", "sc", "sp", "ap", "bg", "ml", "gn", "am", "dz", "qb", "td",
    ]

    /// The only music providers, whatever else an older server still lists: what is searched, picked and streamed.
    static let providers: Set<String> = ["yt", "sc", "sp", "ap"]

    /// Providers Reef no longer has (`store.RETIRED`). Their ids stay in likes, playlists and the library; such a song
    /// plays only from its saved copy.
    static let retiredNames: [String: String] = [
        "mc": "Monochrome", "js": "JioSaavn", "bg": "Bugs", "ml": "Melon", "gn": "Genie", "am": "Amazon Music",
        "dz": "Deezer", "qb": "Qobuz", "td": "TIDAL",
    ]

    /// The canonical form of a well-formed playable id (bare for YouTube, `mc:…` / `js:…` etc. otherwise), else nil.
    /// `[\w.-]{1,128}` after an optional two-letter prefix; a YouTube id must be an 11-character video id.
    static func canonical(_ raw: String) -> String? {
        let (key, native) = split(raw)
        guard sourceKeys.contains(key), (1...128).contains(native.count), native.allSatisfy(isNativeCharacter)
        else { return nil }
        if key == "yt" {
            return isVideoID(native) ? String(native) : nil
        }
        return "\(key):\(native)"
    }

    /// An import row not matched to a song yet (`pq:<6-32 hex>`): listed, never streamed.
    static func isPlaceholder(_ raw: String) -> Bool {
        let (key, native) = split(raw)
        return key == "pq" && (6...32).contains(native.count) && native.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// `yt`, `mc`, `nd`, `js`, … (or `pq` for a placeholder): `store.source_of`.
    static func sourceKey(_ id: String) -> String {
        split(id).key
    }

    private static func split(_ raw: String) -> (key: String, native: Substring) {
        let parts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].count == 2, parts[0].allSatisfy({ $0.isASCII && $0.isLowercase }) {
            return (String(parts[0]), parts[1])
        }
        return ("yt", Substring(raw))
    }

    /// Python's `[\w.-]`: letters, digits and `_` (Unicode, like Python 3's `str` patterns), `.` and `-`.
    private static func isNativeCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "." || character == "-"
    }

    private static func isVideoID(_ native: Substring) -> Bool {
        native.count == 11 && native.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}
