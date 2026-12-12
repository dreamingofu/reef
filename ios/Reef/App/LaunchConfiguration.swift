import Foundation

/// How the app was launched. `-ReefUITestFixtures` (UI tests) swaps the server and the audio pipeline for canned
/// fixtures, so the smoke test never touches the real server or library.
struct LaunchConfiguration: Sendable {
    static let fixturesArgument = "-ReefUITestFixtures"
    /// With fixtures: keep the fixture session saved by the previous launch (a restore test's relaunch).
    static let keepSessionArgument = "-ReefUITestKeepSession"
    /// With fixtures: how the fake verification page answers (`-ReefUITestWebAuth hold|complete|cancel|fail`;
    /// default `complete`). No page is ever opened under fixtures.
    static let webAuthArgument = "-ReefUITestWebAuth"
    /// With fixtures: answer Spotify artwork lookups and images from `SpotifyArtworkFixtures` (otherwise the
    /// fixture server has no such route, like a server from before it).
    static let spotifyArtworkArgument = "-ReefUITestSpotifyArtwork"
    /// With fixtures: the first delete of a kept copy fails like a server I/O error (nothing is deleted).
    static let deleteFailsArgument = "-ReefUITestDeleteFails"
    /// With fixtures: every answer to Home takes six seconds, so a test can leave the page first.
    static let slowHomeArgument = "-ReefUITestSlowHome"
    /// With fixtures: a listener who has played, liked and made nothing yet, so Home's answer holds only charts, moods
    /// and YouTube Music's shelves.
    static let newListenerArgument = "-ReefUITestNewListener"
    /// With fixtures: time passes while a song plays, each song lasts 30 seconds and the next one follows (otherwise
    /// a song stands still).
    static let runningClockArgument = "-ReefUITestRunningClock"

    let usesFixtures: Bool
    var keepsFixtureSession = false
    /// The app is hosting the unit tests: it leaves saved sessions alone.
    var isUnitTestHost = false
    var fixtureWebAuth = "complete"
    var fixtureSpotifyArtwork = false
    var fixtureDeleteFails = false
    var fixtureSlowHome = false
    var fixtureNewListener = false
    var fixtureRunningClock = false

    static var current: LaunchConfiguration {
        #if DEBUG
        let process = ProcessInfo.processInfo
        let arguments = process.arguments
        let webAuth = arguments.firstIndex(of: webAuthArgument).flatMap { index in
            arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
        }
        return LaunchConfiguration(usesFixtures: arguments.contains(fixturesArgument),
                                   keepsFixtureSession: arguments.contains(keepSessionArgument),
                                   isUnitTestHost: process.environment["XCTestConfigurationFilePath"] != nil,
                                   fixtureWebAuth: webAuth ?? "complete",
                                   fixtureSpotifyArtwork: arguments.contains(spotifyArtworkArgument),
                                   fixtureDeleteFails: arguments.contains(deleteFailsArgument),
                                   fixtureSlowHome: arguments.contains(slowHomeArgument),
                                   fixtureNewListener: arguments.contains(newListenerArgument),
                                   fixtureRunningClock: arguments.contains(runningClockArgument))
        #else
        LaunchConfiguration(usesFixtures: false)
        #endif
    }
}
