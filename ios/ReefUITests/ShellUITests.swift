import XCTest

/// The app's frame, on fixtures: the flat strip of destinations (Home, Search, Your Library, Create), Settings from the
/// round Reef initial on each of the three pages, Home's filters made from what Home holds, Create's naming sheet, and a
/// mini player that is only there while something is queued.
final class ShellUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTheStripHoldsTheFourDestinationsInOrderAndNothingIsShownForAnIdlePlayer() throws {
        let app = launch()
        let tabs = ["tab.home", "tab.search", "tab.library", "tab.create"].map { app.buttons[$0] }
        XCTAssertTrue(tabs[0].waitForExistence(timeout: 10))
        XCTAssertEqual(tabs.map(\.label), ["Home", "Search", "Your Library", "Create"])
        let window = app.windows.firstMatch.frame
        for (left, right) in zip(tabs, tabs.dropFirst()) {
            XCTAssertLessThan(left.frame.midX, right.frame.midX)
            XCTAssertEqual(left.frame.width, right.frame.width, accuracy: 1, "evenly spaced")
        }
        for tab in tabs {
            XCTAssertGreaterThanOrEqual(min(tab.frame.width, tab.frame.height), 44 - 0.001)
        }
        XCTAssertEqual(tabs[0].frame.minX, window.minX, accuracy: 1, "the strip runs the whole width")
        XCTAssertEqual(tabs[3].frame.maxX, window.maxX, accuracy: 1)
        XCTAssertTrue(tabs[0].isSelected)
        XCTAssertEqual(app.tabBars.count, 0, "no floating system bar behind it")
        XCTAssertFalse(app.staticTexts["miniPlayer.title"].exists, "nothing is queued")
        XCTAssertFalse(app.buttons["miniPlayer.playPause"].exists)
    }

    @MainActor
    func testTheReefInitialOpensSettingsOnEveryPage() throws {
        let app = launch()
        for tab in ["tab.home", "tab.search", "tab.library"] {
            app.buttons[tab].tap()
            let initial = app.buttons.matching(identifier: "settings.open").allElementsBoundByIndex
                .first { $0.exists && $0.isHittable }
            let button = try XCTUnwrap(initial, tab)
            XCTAssertEqual(button.label, "Settings")
            XCTAssertLessThan(button.frame.midX, 60, "top left")
            XCTAssertGreaterThanOrEqual(min(button.frame.width, button.frame.height), 44 - 0.001)
            button.tap()
            XCTAssertTrue(app.textFields["server.address"].waitForExistence(timeout: 10), tab)
            app.buttons["settings.done"].tap()
            XCTAssertTrue(app.textFields["server.address"].waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.buttons[tab].isSelected, "back on the same page")
        }
    }

    @MainActor
    func testHomesFiltersComeFromWhatItHoldsAndNarrowItsShelves() throws {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        let all = app.buttons["home.filter.all"]
        XCTAssertTrue(all.isSelected)
        for filter in ["songs", "mixes", "artists"] {
            XCTAssertTrue(app.buttons["home.filter.\(filter)"].exists, filter)
        }
        for filter in ["albums", "moods"] {
            XCTAssertFalse(app.buttons["home.filter.\(filter)"].exists, filter)
        }
        app.buttons["home.filter.mixes"].tap()
        XCTAssertTrue(app.staticTexts["Made for you"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Recents"].exists)
        XCTAssertFalse(app.buttons["home.tile.liked"].exists)
        app.buttons["home.filter.artists"].tap()
        XCTAssertTrue(app.staticTexts["Your favorite artists"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Your top mixes"].exists)
        XCTAssertTrue(app.buttons["home.filter.artists"].isSelected)
        XCTAssertFalse(all.isSelected)
        // Pinned: scrolling the shelves leaves the filters where they are.
        all.tap()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 5))
        let top = all.frame.minY
        app.swipeUp()
        XCTAssertEqual(all.frame.minY, top, accuracy: 1)
    }

    @MainActor
    func testCreateNamesARealPlaylistAndOpensItInTheLibrary() throws {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        app.buttons["tab.create"].tap()
        let name = app.textFields["playlist.nameField"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["playlist.create"].isEnabled, "a playlist needs a name")
        app.buttons["playlist.create.cancel"].tap()
        XCTAssertTrue(name.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["tab.home"].isSelected, "Create is no page of its own")

        app.buttons["tab.create"].tap()
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.typeText("Morning Run")
        app.buttons["playlist.create"].tap()
        XCTAssertTrue(app.navigationBars["Morning Run"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["tab.library"].isSelected)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["playlist.f1000001"].waitForExistence(timeout: 10), "listed with the others")
    }

    /// A page asked for from the player's menu opens on the tab under it, with the song still playing.
    @MainActor
    func testThePlayersMenuOpensTheAlbumOnTheTabUnderIt() throws {
        let app = launch()
        XCTAssertTrue(app.buttons["home.filter.songs"].waitForExistence(timeout: 10))
        app.buttons["home.filter.songs"].tap()
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        tide.tap()
        let playing = app.staticTexts["miniPlayer.title"]
        XCTAssertTrue(playing.waitForExistence(timeout: 5))
        playing.tap()
        let more = app.buttons["nowPlaying.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.tap()
        let album = app.buttons["Go to Album"]
        XCTAssertTrue(album.waitForExistence(timeout: 5))
        album.tap()
        XCTAssertTrue(app.navigationBars["Fixture Deep"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["tab.home"].isSelected)
        XCTAssertEqual(playing.label, "Fixture Tide")
        // Another tab and back: the album is still there; a second tap on the tab goes to its first page.
        app.buttons["tab.library"].tap()
        app.buttons["tab.home"].tap()
        XCTAssertTrue(app.navigationBars["Fixture Deep"].waitForExistence(timeout: 5))
        app.buttons["tab.home"].tap()
        XCTAssertTrue(app.staticTexts["To get you started"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures"]
        app.launch()
        return app
    }
}
