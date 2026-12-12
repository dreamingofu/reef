import XCTest

/// Work that outlasts the page or the touch that started it: Home still loading when Search opens, a drag on the
/// player's timeline that is taken away or that another song overtakes, and a new playlist the server is slow to make.
final class AcceptanceRepairUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Search's tiles

    @MainActor
    func testSearchGetsItsTilesWhenHomeIsLeftMidLoad() throws {
        let app = launch(["-ReefUITestSlowHome"])
        let search = app.buttons["tab.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        XCTAssertTrue(app.descendants(matching: .any)["search.browse.loading"].firstMatch.waitForExistence(timeout: 3),
                      "the page says its tiles are on their way")
        attach("tiles-pending")
        XCTAssertTrue(app.buttons["search.browse.0"].waitForExistence(timeout: 15), "without going back to Home")
        XCTAssertTrue(app.buttons["search.browse.0"].label.contains("Chill"))
        XCTAssertFalse(app.descendants(matching: .any)["search.browse.loading"].firstMatch.exists)
        XCTAssertEqual(app.keyboards.count, 0)
        XCTAssertTrue(search.isSelected)
        attach("tiles-loaded")

        // Search works as ever.
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        field.tap()
        field.typeText("Tide\n")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
        // Home came along, and asks again on return without hiding what it has.
        app.buttons["tab.home"].tap()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 3))
    }

    @MainActor
    func testSearchGetsTheNewServersTilesWhileItIsTheOpenTab() throws {
        let app = launch(["-ReefUITestSlowHome"])
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 20))
        app.buttons["tab.search"].tap()
        XCTAssertTrue(app.buttons["search.browse.0"].waitForExistence(timeout: 5))
        app.buttons.matching(identifier: "settings.open").allElementsBoundByIndex.first { $0.isHittable }?.tap()
        let address = app.textFields["server.address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.tap()
        address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 60) + "https://other.invalid\n")
        app.buttons["settings.done"].tap()
        XCTAssertTrue(address.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["tab.search"].isSelected)
        XCTAssertTrue(app.buttons["search.browse.0"].waitForExistence(timeout: 15), "without a visit to Home")
        XCTAssertEqual(app.keyboards.count, 0)
        app.buttons.matching(identifier: "settings.open").allElementsBoundByIndex.first { $0.isHittable }?.tap()
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        XCTAssertEqual(address.value as? String, "https://other.invalid", "the server did change")
    }

    // MARK: - The timeline

    @MainActor
    func testDraggingTheTimelineSeeksOnReleaseThereAndInTheLyrics() throws {
        let app = launch()
        openPlayer(app)
        let line = app.sliders["Position"]
        XCTAssertEqual(seconds(line), 0)
        // Songs last 180 seconds and stand still here, so the line holds where it was let go.
        point(line, 0.1).press(forDuration: 0.1, thenDragTo: point(line, 0.5))
        waitUntil { abs(self.seconds(line) - 90) <= 4 }
        app.buttons["nowPlaying.lyrics"].tap()
        XCTAssertTrue(app.buttons["lyrics.close"].waitForExistence(timeout: 5))
        let under = app.sliders.matching(identifier: "Position").allElementsBoundByIndex.last { $0.isHittable }
        let lyricsLine = try XCTUnwrap(under)
        XCTAssertEqual(seconds(lyricsLine), 90, accuracy: 4)
        point(lyricsLine, 0.5).press(forDuration: 0.1, thenDragTo: point(lyricsLine, 0.25))
        waitUntil { abs(self.seconds(lyricsLine) - 45) <= 4 }
        app.buttons["lyrics.close"].tap()
        XCTAssertTrue(app.buttons["lyrics.close"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(seconds(line), 45, accuracy: 4)
    }

    /// Another app comes forward with a finger still on the line, so its touch is cancelled, never released: no seek, and
    /// the line goes on with the song.
    @MainActor
    func testATimelineDragTheSystemCancelsLeavesTheSongGoing() throws {
        let app = launch(["-ReefUITestRunningClock"])
        openPlayer(app)
        let line = app.sliders["Position"]
        // Fires while the finger is held down below (the event's wait runs the run loop).
        var left = false
        let leave = Timer(timeInterval: 2.5, repeats: false) { _ in
            MainActor.assumeIsolated {
                left = true
                XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
            }
        }
        RunLoop.main.add(leave, forMode: .common)
        point(line, 0.5).press(forDuration: 0.1, thenDragTo: point(line, 0.95), withVelocity: .default,
                               thenHoldForDuration: 5)
        XCTAssertTrue(left)
        XCTAssertNotEqual(app.state, .runningForeground, "gone before the finger lifted")
        app.activate()
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        // 28.5 is where the finger pointed.
        let after = seconds(line)
        attach("after-cancelled-drag")
        waitUntil { self.seconds(line) != after }
        XCTAssertNotEqual(seconds(line), 28)
    }

    /// The song ends under the finger: the next one starts from its own beginning, whatever the finger does.
    @MainActor
    func testASongThatStartsDuringADragIsNotSought() throws {
        let app = launch(["-ReefUITestRunningClock"])
        openPlayer(app)
        let line = app.sliders["Position"]
        let title = app.staticTexts["nowPlaying.title"]
        XCTAssertEqual(title.label, "Fixture Tide")
        point(line, 0.75).tap()
        XCTAssertGreaterThan(seconds(line), 18)
        // About seven seconds are left; the finger stays down for ten.
        point(line, 0.75).press(forDuration: 0.1, thenDragTo: point(line, 0.9), withVelocity: .default,
                                thenHoldForDuration: 10)
        XCTAssertEqual(title.label, "Fixture Current")
        let after = seconds(line)
        XCTAssertLessThan(after, 15, "the drag was the last song's")
        waitUntil { self.seconds(line) >= after + 2 }
    }

    // MARK: - Create

    @MainActor
    func testAPlaylistBeingMadeHoldsItsSheetUntilTheServerAnswers() throws {
        let app = launch()
        let name = openCreate(app)
        name.typeText("Slow Mix")
        app.buttons["playlist.create"].tap()
        let cancel = app.buttons["playlist.create.cancel"]
        waitUntil { !cancel.isEnabled }
        XCTAssertFalse(name.isEnabled)
        XCTAssertFalse(app.buttons["playlist.create"].isEnabled)
        attach("create-pending")
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12))
        top.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        XCTAssertTrue(cancel.exists, "pulling it down doesn't leave the playlist behind")
        XCTAssertTrue(app.navigationBars["Slow Mix"].waitForExistence(timeout: 15))
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5), "the sheet closes")
        app.buttons["tab.library"].tap()
        XCTAssertTrue(app.buttons["playlist.f1000001"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["playlist.f1000002"].exists, "made once")
    }

    @MainActor
    func testARefusedNameCanBeChangedAndALostAnswerIsNotSentAgain() throws {
        let app = launch()
        let name = openCreate(app)
        name.typeText("Refused")
        app.buttons["playlist.create"].tap()
        dismissAlert(app, saying: "Couldn't create")
        XCTAssertEqual(name.value as? String, "Refused", "the name is kept")
        XCTAssertTrue(app.buttons["playlist.create.cancel"].isEnabled)
        name.tap()
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 7) + "Lost Mix")
        app.buttons["playlist.create"].tap()
        dismissAlert(app, saying: "may have been created")
        attach("create-uncertain")
        XCTAssertTrue(name.exists, "nothing opened")
        app.buttons["playlist.create.cancel"].tap()
        XCTAssertTrue(name.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["tab.home"].isSelected)
        app.buttons["tab.library"].tap()
        XCTAssertTrue(app.buttons["playlist.f1000001"].waitForExistence(timeout: 10), "the server had made it")
        XCTAssertFalse(app.buttons["playlist.f1000002"].exists, "once")
    }

    // MARK: - Helpers

    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures"] + arguments
        app.launch()
        return app
    }

    /// Plays Home's first song (two more follow it) and opens the player.
    @MainActor
    private func openPlayer(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["home.filter.songs"].waitForExistence(timeout: 10))
        app.buttons["home.filter.songs"].tap()
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        tide.tap()
        let playing = app.staticTexts["miniPlayer.title"]
        XCTAssertTrue(playing.waitForExistence(timeout: 5))
        playing.tap()
        XCTAssertTrue(app.sliders["Position"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func openCreate(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        app.buttons["tab.create"].tap()
        let name = app.textFields["playlist.nameField"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        return name
    }

    @MainActor
    private func dismissAlert(_ app: XCUIApplication, saying words: String) {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
        XCTAssertTrue(text.contains(words), text)
        alert.buttons.firstMatch.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func point(_ line: XCUIElement, _ fraction: CGFloat) -> XCUICoordinate {
        line.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5))
    }

    /// The slider's "1:30", in seconds.
    @MainActor
    private func seconds(_ line: XCUIElement) -> Double {
        let parts = (line.value as? String ?? "").split(separator: ":").compactMap { Double($0) }
        return parts.count == 2 ? parts[0] * 60 + parts[1] : -1
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date.now.addingTimeInterval(6)
        while Date.now < deadline {
            if condition() { return }
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTFail("condition not met", file: file, line: line)
    }
}
