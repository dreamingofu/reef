#if DEBUG
import Foundation

/// `-ReefUITestAllSources` (with fixtures): the server also lists SoundCloud and the four provider services, so every
/// source key the app knows (all 14) is on offer, for the Search source strip's tests. Each answers one song.
extension Fixtures {
    static let allSourcesArgument = "-ReefUITestAllSources"

    static var allSourcesRows: [[String: Any]] {
        guard ProcessInfo.processInfo.arguments.contains(allSourcesArgument) else { return [] }
        return [("sc", "SoundCloud"), ("am", "Amazon Music"), ("dz", "Deezer"), ("qb", "Qobuz"), ("td", "TIDAL")].map {
            ["key": $0.0, "name": $0.1, "can_keep": false, "codec_label": "", "default": false]
        }
    }

    static let allSourcesSongs: [String: [Track]] = [
        "sc": [Track(id: "sc:fixSC001", title: "Fixture SoundCloud Song", artist: "Fixture Band", duration: 206)],
        "am": [Track(id: "am:fixAM001", title: "Fixture Amazon Song", artist: "Fixture Band", duration: 207)],
        "dz": [Track(id: "dz:3135556", title: "Fixture Deezer Song", artist: "Fixture Band", duration: 208)],
        "qb": [Track(id: "qb:fixQB001", title: "Fixture Qobuz Song", artist: "Fixture Band", duration: 209)],
        "td": [Track(id: "td:77640617", title: "Fixture TIDAL Song", artist: "Fixture Band", duration: 210)],
    ]
}
#endif
