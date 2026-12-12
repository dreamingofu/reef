#if DEBUG
import Foundation

/// `-ReefUITestAllSources` (with fixtures): an older server, which still lists its library and every provider Reef has
/// retired (all 14 keys) and sends no `library` with its settings. The app must offer only the four providers.
extension Fixtures {
    static let allSourcesArgument = "-ReefUITestAllSources"

    static var allSourcesRows: [[String: Any]] {
        guard isOlderServer else { return [] }
        return [("mc", "Monochrome"), ("nd", "Library"), ("js", "JioSaavn"), ("am", "Amazon Music"), ("dz", "Deezer"),
                ("qb", "Qobuz"), ("td", "TIDAL")].map {
            ["key": $0.0, "name": $0.1, "can_keep": false, "codec_label": "", "default": false]
        } + [catalogSource("bg", "Bugs"), catalogSource("ml", "Melon"), catalogSource("gn", "Genie")]
    }

    static var isOlderServer: Bool { ProcessInfo.processInfo.arguments.contains(allSourcesArgument) }

    static let allSourcesSongs: [String: [Track]] = [
        "sc": [Track(id: "sc:fixSC001", title: "Fixture SoundCloud Song", artist: "Fixture Band", duration: 206)],
        "am": [Track(id: "am:fixAM001", title: "Fixture Amazon Song", artist: "Fixture Band", duration: 207)],
        "dz": [Track(id: "dz:3135556", title: "Fixture Deezer Song", artist: "Fixture Band", duration: 208)],
        "qb": [Track(id: "qb:fixQB001", title: "Fixture Qobuz Song", artist: "Fixture Band", duration: 209)],
        "td": [Track(id: "td:77640617", title: "Fixture TIDAL Song", artist: "Fixture Band", duration: 210)],
    ]
}
#endif
