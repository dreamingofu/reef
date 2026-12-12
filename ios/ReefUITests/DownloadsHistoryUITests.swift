import XCTest

/// "Download to Android" and recent searches in the fixture app: a song from its row, a saved and a public playlist from
/// their pages (progress, then on Android), deleting a kept copy (confirm, cancel, a failure that says why) with the
/// mini player still playing, and recent searches shown while the field is focused or typed, searched again by a tap.
/// Nothing reaches a real server or library. Screenshots are kept for review.
final class DownloadsHistoryUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - A song

    @MainActor
    func testDownloadASongFromItsRowThenDeleteItsCopyOnAndroid() throws {
        let app = launch()
        app.buttons["tab.search"].tap()
        search(app, "Tide")
        let row = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        assertNoKeyboard(app)  // Return puts it away; the list settles before the tap
        reveal(row, in: app)
        row.tap()
        assertPlaying(app, "Fixture Tide")

        let download = app.buttons["track.download.fixAAAAAAA1"].firstMatch
        reveal(download, in: app)
        XCTAssertEqual(download.label, "Download “Fixture Tide” to Android")
        attach("row-download")
        download.tap()
        let downloaded = element(app, "track.downloaded.fixAAAAAAA1")
        XCTAssertTrue(downloaded.waitForExistence(timeout: 25), "the row says the song is on Android once saved")
        XCTAssertEqual(downloaded.label, "Downloaded to Android")
        XCTAssertFalse(download.exists)
        attach("row-downloaded")

        // The player says so too.
        app.staticTexts["miniPlayer.title"].tap()
        let player = element(app, "nowPlaying.download")
        XCTAssertTrue(player.waitForExistence(timeout: 5))
        XCTAssertEqual(player.label, "Downloaded to Android")
        attach("player-downloaded")
        app.buttons["Done"].tap()

        // Kept Songs: delete it from Android, cancelling once first.
        app.buttons["tab.library"].tap()
        app.buttons["library.kept"].tap()
        let kept = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(kept.waitForExistence(timeout: 10))
        app.buttons["track.more.fixAAAAAAA1"].firstMatch.tap()
        app.buttons["Delete from Android…"].tap()
        let alert = app.alerts["Delete from Android?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        assertExplains(alert, song: "Fixture Tide")
        attach("delete-confirmation")
        alert.buttons["Cancel"].firstMatch.tap()
        waitUntil { !alert.exists }
        XCTAssertTrue(kept.exists, "cancelling deletes nothing")

        app.buttons["track.more.fixAAAAAAA1"].firstMatch.tap()
        app.buttons["Delete from Android…"].tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        confirmDelete(app)
        waitUntil { !kept.exists }
        XCTAssertTrue(app.buttons["track.fixKEPT0001"].firstMatch.exists, "the other kept song stays")
        assertPlaying(app, "Fixture Tide")
        attach("deleted")

        // Back in Search, the song can be downloaded again.
        app.buttons["tab.search"].tap()
        let again = app.buttons["track.download.fixAAAAAAA1"].firstMatch
        reveal(again, in: app)
        XCTAssertFalse(element(app, "track.downloaded.fixAAAAAAA1").exists)
    }

    @MainActor
    func testADeleteThatFailsSaysWhyAndKeepsTheCopy() throws {
        let app = launch(arguments: ["-ReefUITestDeleteFails"])
        app.buttons["tab.library"].tap()
        app.buttons["library.kept"].tap()
        let kept = app.buttons["track.fixKEPT0001"].firstMatch
        XCTAssertTrue(kept.waitForExistence(timeout: 10))
        kept.swipeLeft()
        let swipe = app.buttons["Delete from Android"].firstMatch
        XCTAssertTrue(swipe.waitForExistence(timeout: 5))
        attach("swipe-delete")
        swipe.tap()
        let confirmation = app.alerts["Delete from Android?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        assertExplains(confirmation, song: "Kept Fixture")
        confirmDelete(app)
        let alert = app.alerts["Something Went Wrong"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Nothing was deleted'"))
            .firstMatch.exists)
        attach("delete-failed")
        alert.buttons["OK"].tap()
        XCTAssertTrue(kept.exists, "the copy is still listed")
    }

    // MARK: - Playlists

    @MainActor
    func testDownloadASavedPlaylistToAndroid() throws {
        let app = launch()
        openFromSuggestions(app, "search.saved.a1b2c3d4")
        XCTAssertTrue(app.navigationBars["Road Trip"].waitForExistence(timeout: 10))
        downloadPage(app, songs: 2, finally: "All 3 songs are on Android")
        for id in ["fixAAAAAAA1", "fixAAAAAAA2", "fixKEPT0001"] {
            let mark = element(app, "track.downloaded.\(id)")
            reveal(mark, in: app)  // a compact phone shows two rows above the player
            XCTAssertTrue(mark.exists, id)
        }
    }

    @MainActor
    func testDownloadAPublicPlaylistToAndroid() throws {
        let app = launch()
        openFromSuggestions(app, "card.PLfixtureplaylist01")
        XCTAssertTrue(app.staticTexts["page.title"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["page.title"].label, "Fixture Waves")
        downloadPage(app, songs: 2, finally: "All 2 songs are on Android")
    }

    // MARK: - Recent searches

    @MainActor
    func testRecentSearchesShowWhileTypingAndSearchAgain() throws {
        let app = launch()
        app.buttons["tab.search"].tap()
        let field = searchField(app)
        search(app, "Tide")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
        let source = app.buttons["search.source"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        let pickedSource = source.value as? String
        XCTAssertEqual(pickedSource, "YouTube, Default")
        search(app, "Current", replacing: true)
        XCTAssertTrue(app.buttons["track.fixAAAAAAA2"].firstMatch.waitForExistence(timeout: 10))

        // Empty: every recent search, newest first.
        app.buttons["search.clear"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["search.recent"].waitForExistence(timeout: 5))
        XCTAssertEqual(recent(app).map(\.label), ["Current", "Tide"])
        attach("recent-focused-empty")

        // Typing: the matching ones, above the live suggestions, keyboard still up.
        field.typeText("ti")
        XCTAssertTrue(app.buttons["search.suggestion.query"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(recent(app).map(\.label), ["Tide"])
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        attach("recent-while-typing")

        // A tap searches it again, with the same source, keyboard away.
        recent(app)[0].tap()
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, "Tide")
        XCTAssertFalse(app.staticTexts["search.recent"].exists, "the results show, not the recent searches")
        XCTAssertEqual(source.value as? String, pickedSource)
        assertNoKeyboard(app)

        // Forget one, then all.
        app.buttons["search.clear"].tap()
        XCTAssertTrue(app.staticTexts["search.recent"].waitForExistence(timeout: 5))
        XCTAssertEqual(recent(app).map(\.label), ["Tide", "Current"])
        app.buttons["search.recent.remove"].firstMatch.tap()
        waitUntil { self.recent(app).map(\.label) == ["Current"] }
        app.buttons["search.recent.clear"].tap()
        waitUntil { !app.staticTexts["search.recent"].exists }
        attach("recent-cleared")
    }

    // MARK: - Helpers

    @MainActor
    private func downloadPage(_ app: XCUIApplication, songs: Int, finally done: String) {
        let button = app.buttons["page.download"]
        reveal(button, in: app)
        let status = app.staticTexts["page.download.status"]
        XCTAssertEqual(status.label, "\(songs) songs not on Android yet")
        attach("page-before")
        button.tap()
        let confirm = app.buttons["Download \(songs) songs"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Download \(songs) songs to Android?"].exists)
        attach("page-confirm")
        confirm.tap()
        waitUntil(timeout: 10) { status.label.hasPrefix("Downloading \(songs) songs to Android") }
        attach("page-downloading")
        waitUntil(timeout: 30) { status.label == done }
        XCTAssertFalse(button.isEnabled, "nothing left to download")
        attach("page-done")
    }

    @MainActor
    private func openFromSuggestions(_ app: XCUIApplication, _ identifier: String) {
        app.buttons["tab.search"].tap()
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if let text = field.value as? String, !text.isEmpty, text != "Songs, artists, lyrics or a link" {
            app.buttons["search.clear"].tap()
        }
        field.typeText("Road")
        XCTAssertTrue(app.staticTexts["search.suggestions.songs"].waitForExistence(timeout: 10))
        // On a compact phone the keyboard leaves room for barely two rows: put it away (Cancel keeps the text and
        // the suggestions), as scrolling would.
        if app.buttons["search.cancel"].exists {
            app.buttons["search.cancel"].tap()
        }
        let target = app.buttons[identifier].firstMatch
        reveal(target, in: app)
        target.tap()
    }

    @MainActor
    private func recent(_ app: XCUIApplication) -> [XCUIElement] {
        app.buttons.matching(identifier: "search.recent.item").allElementsBoundByIndex.filter(\.exists)
    }

    @MainActor
    private func launch(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures"] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func searchField(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["search.field"].firstMatch
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func search(_ app: XCUIApplication, _ text: String, replacing: Bool = false) {
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        if replacing {
            app.buttons["search.clear"].tap()
        } else {
            field.tap()
        }
        field.typeText(text + "\n")
    }

    @MainActor
    private func assertPlaying(_ app: XCUIApplication, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let label = app.staticTexts["miniPlayer.title"]
        XCTAssertTrue(label.waitForExistence(timeout: 5), file: file, line: line)
        waitUntil(file: file, line: line) { label.label == title }
    }

    /// The confirmation's destructive button.
    @MainActor
    private func confirmDelete(_ app: XCUIApplication) {
        let button = app.alerts["Delete from Android?"].buttons["Delete from Android"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    /// The confirmation names the song once and says what goes and what stays.
    @MainActor
    private func assertExplains(_ alert: XCUIElement, song: String, file: StaticString = #filePath, line: UInt = #line) {
        let message = explanation(alert)
        XCTAssertTrue(message.exists, file: file, line: line)
        XCTAssertEqual(message.label, "Only the copy on your Android server is deleted. Your likes and playlists keep "
                       + "it.\n\nSong: “\(song)”", file: file, line: line)
        XCTAssertTrue(alert.buttons["Cancel"].firstMatch.exists, file: file, line: line)
    }

    @MainActor
    private func explanation(_ alert: XCUIElement) -> XCUIElement {
        alert.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Only the copy on your Android server'"))
            .firstMatch
    }

    @MainActor
    private func assertNoKeyboard(_ app: XCUIApplication,
                                  file: StaticString = #filePath, line: UInt = #line) {
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        let keyboard = app.keyboards.firstMatch
        let deadline = Date.now.addingTimeInterval(4)
        while keyboard.exists, Date.now < deadline {
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTAssertFalse(keyboard.exists, "the keyboard went away", file: file, line: line)
    }

    /// Scrolls until `element` sits wholly between the pinned field (or the navigation bar) and the mini player or the
    /// keyboard, dragging in the list's leading margin.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication,
                        file: StaticString = #filePath, line: UInt = #line) {
        _ = element.waitForExistence(timeout: 5)
        for attempt in 0..<30 {
            let area = visibleArea(app)
            let frame = element.exists ? element.frame : .null
            if !frame.isEmpty, frame.minY >= area.minY, frame.maxY <= area.maxY, element.isHittable {
                return
            }
            let step = area.height * 0.4
            let distance: CGFloat
            if frame.isEmpty {
                distance = (attempt < 15 ? -2 : 2) * step
            } else if frame.minY < area.minY {
                distance = min(step, area.minY - frame.minY + 24)
            } else {
                distance = -min(step, frame.maxY - area.maxY + 24)
            }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = area.minX + 24
            origin.withOffset(CGVector(dx: x, dy: area.midY - distance / 2))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x, dy: area.midY + distance / 2)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        attach("not-visible")
        XCTFail("not wholly visible: \(element)", file: file, line: line)
    }

    @MainActor
    private func visibleArea(_ app: XCUIApplication) -> CGRect {
        let window = app.windows.firstMatch.frame
        let field = searchField(app)
        let bar = app.navigationBars.firstMatch
        var top = field.exists && field.isHittable ? field.frame.maxY + 8 : (bar.exists ? bar.frame.maxY : window.minY + 60)
        // Search pins its source and filter under the field.
        for id in ["search.source", "search.filters", "home.filter.all", "library.category.songs"] {
            let pinned = app.descendants(matching: .any)[id].firstMatch
            if pinned.exists, pinned.isHittable { top = max(top, pinned.frame.maxY + 8) }
        }
        var bottom = window.maxY - 100
        let player = app.buttons["miniPlayer.playPause"]
        if player.exists {
            bottom = min(bottom, player.frame.minY - 8)
        }
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            bottom = min(bottom, keyboard.frame.minY - 8)
        }
        return CGRect(x: window.minX, y: top, width: window.width, height: max(80, bottom - top))
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) {
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            if condition() { return }
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTFail("condition not met", file: file, line: line)
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
