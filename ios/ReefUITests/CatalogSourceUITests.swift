import XCTest

/// Catalog sources in the fixture app (`-ReefUITestFixtures`): the source picker and Now Playing say a catalog song
/// plays a matched recording, and Keep isn't offered for one.
final class CatalogSourceUITests: XCTestCase {
    private static let spotifySong = "sp:4PTG3Z6ehGkBFwjybzWkR8"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testACatalogSongSaysItPlaysMatchedAudioAndCantBeKept() throws {
        let app = launch()
        pickSpotify(app)

        let row = app.buttons["track.\(Self.spotifySong)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let title = app.staticTexts["miniPlayer.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        waitUntil { title.label == "Fixture Spotify Song" }
        title.tap()
        let matched = app.descendants(matching: .any)["nowPlaying.matchedAudio"].firstMatch
        XCTAssertTrue(matched.waitForExistence(timeout: 5))
        XCTAssertEqual(matched.label, "Spotify · Matched audio")
        app.buttons["Done"].tap()

        // Its actions: everything but Download (the server can't keep a matched song).
        app.buttons["track.more.\(Self.spotifySong)"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Add to Playlist…"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Download to Android"].exists)
        XCTAssertFalse(app.buttons["track.download.\(Self.spotifySong)"].exists)
    }

    @MainActor
    func testADirectSourceSongHasNoMatchedLabel() throws {
        let app = launch()
        app.tabBars.buttons["Search"].tap()
        search(app, "fixture")
        let row = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let title = app.staticTexts["miniPlayer.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        waitUntil { title.label == "Fixture Tide" }
        title.tap()
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["nowPlaying.matchedAudio"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["search.source.matched"].exists)
    }

    // MARK: - Helpers

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures"]
        app.launch()
        return app
    }

    /// Search "fixture" on Spotify, checking its logo and the note under the strip say the audio is matched.
    @MainActor
    private func pickSpotify(_ app: XCUIApplication) {
        app.tabBars.buttons["Search"].tap()
        search(app, "fixture")
        let strip = app.descendants(matching: .any)["search.source"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 10))
        let spotify = app.buttons["search.source.sp"].firstMatch
        XCTAssertTrue(spotify.waitForExistence(timeout: 5))
        for _ in 0..<6 where !spotify.isHittable {
            strip.swipeLeft()
        }
        XCTAssertEqual(spotify.label, "Spotify")
        XCTAssertEqual(spotify.value as? String, "Matched audio")
        spotify.tap()
        waitUntil { spotify.isSelected }
        let note = app.descendants(matching: .any)["search.source.matched"].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertEqual(note.label, "Spotify songs play as a matched recording from YouTube or Monochrome.")
    }

    @MainActor
    private func search(_ app: XCUIApplication, _ text: String) {
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(text + "\n")
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date.now.addingTimeInterval(5)
        while Date.now < deadline {
            if condition() { return }
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTFail("condition not met", file: file, line: line)
    }
}
