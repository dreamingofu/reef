/// The browse ids `app.py` accepts for its YouTube Music pages; anything else is never routed to (the server
/// would answer 404).
enum BrowseID {
    /// `/api/album/<id>`: `MPRE…` or an album's audio playlist `OLAK5uy_…` (`ALBUM_ID` / `AUDIO_LIST_ID`).
    static func album(_ raw: String) -> String? {
        for prefix in ["MPRE", "OLAK5uy_"] where raw.hasPrefix(prefix) {
            let rest = raw.dropFirst(prefix.count)
            return (6...60).contains(rest.count) && rest.allSatisfy(isWordOrDash) ? raw : nil
        }
        return nil
    }

    /// `/api/artist/<id>`: `UC` and 22 more (`CHANNEL_ID`).
    static func artist(_ raw: String) -> String? {
        raw.hasPrefix("UC") && raw.count == 24 && raw.allSatisfy(isWordOrDash) ? raw : nil
    }

    /// `/api/playlist/<id>`: 12-80 of `[A-Za-z0-9_-]` (`LIST_ID`).
    static func playlist(_ raw: String) -> String? {
        (12...80).contains(raw.count) && raw.allSatisfy(isWordOrDash) ? raw : nil
    }

    /// `/api/mood?params=`: 8-300 of `[A-Za-z0-9_%=-]` (`MOOD_PARAMS`).
    static func moodParams(_ raw: String) -> String? {
        (8...300).contains(raw.count) && raw.allSatisfy { isWordOrDash($0) || $0 == "%" || $0 == "=" } ? raw : nil
    }

    /// A local playlist (`playlists.valid_id`): 8 lowercase hex digits.
    static func localPlaylist(_ raw: String) -> String? {
        raw.count == 8 && raw.allSatisfy { $0.isHexDigit && !$0.isUppercase } ? raw : nil
    }

    private static func isWordOrDash(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-")
    }
}
