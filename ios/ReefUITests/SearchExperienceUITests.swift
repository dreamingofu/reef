import XCTest

/// Search's pinned field in the fixture app: the tab bar never brings up the keyboard (only Find Music on an empty Home
/// does), the query and results outlast tab switches while every entry returns to Search's first page, suggestions
/// play and open pages with the keyboard gone, lyrics matches leave out the ordinary songs and retry on their own,
/// and Home shows Spotify art without the Spotify mark. Screenshots are kept for review.
final class SearchExperienceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTabEntryAndReentryKeepTheKeyboardClosedAndTheQueryAndResults() throws {
        let app = launch()
        app.buttons["tab.search"].tap()
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        assertNoKeyboard(app, "the tab bar never brings up the keyboard")
        attach("entry-no-keyboard")
        // Discovery: the page's name and Home's moods to browse by, until the field is used.
        XCTAssertTrue(app.staticTexts["Browse all"].exists)
        XCTAssertTrue(app.buttons["search.browse.0"].label.contains("Chill"))
        XCTAssertFalse(app.buttons["search.cancel"].exists)

        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["search.cancel"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Browse all"].exists)
        field.typeText("Tide\n")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
        assertNoKeyboard(app, "Return puts the keyboard away")

        let artist = app.buttons["card.UCfixtureartist000000001"].firstMatch
        reveal(artist, in: app)
        artist.tap()
        XCTAssertTrue(app.staticTexts["Popular"].waitForExistence(timeout: 10))

        app.buttons["tab.home"].tap()
        XCTAssertTrue(app.buttons["home.filter.all"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["home.search"].exists)
        app.buttons["tab.search"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Popular"].exists, "every entry starts on Search's first page")
        assertNoKeyboard(app, "nor does coming back")
        XCTAssertEqual(field.value as? String, "Tide")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.exists, "the results are still there")
        // Pinned: scrolling the results leaves the field where it is.
        let top = field.frame.minY
        app.swipeUp()
        app.swipeUp()
        XCTAssertEqual(field.frame.minY, top, accuracy: 1)
        XCTAssertTrue(field.isHittable)
        app.swipeDown()
        app.swipeDown()
        attach("reentry-no-keyboard")
    }

    @MainActor
    func testFindMusicOnEmptyHomeFocusesTheField() throws {
        let app = launch(arguments: ["-ReefUITestNewListener"])
        let find = app.buttons["home.empty.search"]
        XCTAssertTrue(find.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["home.filter.all"].isSelected)
        XCTAssertFalse(app.buttons["home.search"].exists)
        find.tap()
        XCTAssertTrue(app.buttons["tab.search"].isSelected)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        attach("home-find-music-focused")
        // Typed without tapping the field: typeText fails unless it already has the keyboard focus.
        searchField(app).typeText("Current\n")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA2"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testSuggestionsPlayAndOpenPagesWithTheKeyboardGone() throws {
        let app = launch()
        app.buttons["tab.search"].tap()
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Road")
        XCTAssertTrue(app.staticTexts["search.suggestions.songs"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        attach("suggestions")

        // A song plays its suggestions from itself; the keyboard goes first.
        let song = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(song.isHittable)
        song.tap()
        assertNoKeyboard(app, "playing a suggestion puts the keyboard away")
        let title = app.staticTexts["miniPlayer.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Fixture Tide")
        XCTAssertEqual(field.value as? String, "Road", "the text stays, still unsearched")
        attach("song-played-keyboard-gone")

        // The saved playlist is the listener's own page; the public one is YouTube Music's.
        let saved = app.buttons["search.saved.a1b2c3d4"].firstMatch
        reveal(saved, in: app)
        saved.tap()
        XCTAssertTrue(app.navigationBars["Road Trip"].waitForExistence(timeout: 10))
        assertNoKeyboard(app, "a saved playlist opens without the keyboard")
        attach("saved-playlist")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        let publicList = app.buttons["card.PLfixtureplaylist01"].firstMatch
        XCTAssertTrue(app.staticTexts["search.suggestions.publicPlaylists"].waitForExistence(timeout: 5))
        reveal(publicList, in: app)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        if !publicList.isHittable {
            reveal(publicList, in: app)
        }
        publicList.tap()
        XCTAssertTrue(app.staticTexts["page.title"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["page.title"].label, "Fixture Waves")
        assertNoKeyboard(app, "a public playlist opens without the keyboard")
        attach("public-playlist")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        let artist = app.buttons["card.UCfixtureartist000000001"].firstMatch
        reveal(artist, in: app)
        artist.tap()
        XCTAssertTrue(app.staticTexts["Popular"].waitForExistence(timeout: 10))
        assertNoKeyboard(app, "an artist opens without the keyboard")
        attach("artist")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Clear: the suggestions go at once.
        let clear = app.buttons["search.clear"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        XCTAssertFalse(app.staticTexts["search.suggestions.songs"].exists)
        XCTAssertFalse(app.buttons["search.saved.a1b2c3d4"].exists)
    }

    /// The arrow beside a completion takes it into the field to go on typing; Cancel first puts the keyboard away, then
    /// leaves the search; a browse tile opens its page.
    @MainActor
    func testCompletionsFillTheFieldAndCancelLeavesForTheBrowseTiles() throws {
        let app = launch()
        app.buttons["tab.search"].tap()
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Road")
        let fill = app.buttons["search.suggestion.fill"].firstMatch
        XCTAssertTrue(fill.waitForExistence(timeout: 10))
        fill.tap()
        waitUntil { field.value as? String == "Road remix" }
        XCTAssertTrue(app.keyboards.firstMatch.exists, "still typing")

        let cancel = app.buttons["search.cancel"]
        cancel.tap()
        assertNoKeyboard(app, "Cancel puts the keyboard away first")
        XCTAssertEqual(field.value as? String, "Road remix", "and keeps what was typed")
        cancel.tap()
        XCTAssertTrue(app.staticTexts["Browse all"].waitForExistence(timeout: 5))
        XCTAssertFalse(cancel.exists)
        attach("discovery")

        app.buttons["search.browse.0"].tap()
        XCTAssertTrue(app.navigationBars["Chill"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["card.PLfixtureplaylist01"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testLyricsMatchesLeaveOutTheOrdinarySongsAndRetryOnTheirOwn() throws {
        let app = launch()
        app.buttons["tab.search"].tap()
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("first fixture line\n")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
        let match = app.buttons["track.fixLYRIC001"].firstMatch
        reveal(match, in: app)
        let header = app.staticTexts["search.lyrics"]
        XCTAssertTrue(header.exists)
        // The lyrics search found Fixture Tide too; it shows only among the ordinary songs, above the section.
        let below = app.buttons.matching(identifier: "track.fixAAAAAAA1").allElementsBoundByIndex
            .filter { $0.exists && $0.frame.minY > header.frame.minY }
        XCTAssertTrue(below.isEmpty, "Fixture Tide repeated under Lyrics Matches")
        XCTAssertGreaterThan(match.frame.minY, header.frame.minY)
        attach("lyrics-matches")

        app.buttons["search.clear"].tap()
        field.typeText("flaky lyric words\n")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10),
                      "the ordinary results don't wait for the lyrics")
        let retry = app.buttons["search.lyrics.retry"]
        reveal(retry, in: app)
        attach("lyrics-failed")
        retry.tap()
        XCTAssertTrue(app.buttons["track.fixLYRIC001"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(retry.exists)
    }

    @MainActor
    func testHomeShowsSpotifyArtWithoutTheSpotifyMark() throws {
        let app = launch(arguments: ["-ReefUITestSpotifyArtwork"])
        let card = app.buttons["track.fixAAAAAAA1"].firstMatch
        reveal(card, in: app)
        // Its first view got the server's cover, and that is never swapped while it shows.
        RunLoop.current.run(until: .now.addingTimeInterval(2))
        XCTAssertEqual(color(at: CGPoint(x: card.frame.midX, y: card.frame.minY + 40)), .other)
        // Scrolled away and back, the card has Spotify's art.
        for _ in 0..<4 { app.swipeUp(velocity: .fast) }
        for _ in 0..<5 { app.swipeDown(velocity: .fast) }
        reveal(card, in: app)
        // The art is Spotify's, and nothing says so, VoiceOver included.
        waitUntil { self.color(at: CGPoint(x: card.frame.midX, y: card.frame.minY + 40)) == .crimson }
        let text = CGRect(x: card.frame.minX, y: card.frame.minY + card.frame.width,
                          width: card.frame.width, height: card.frame.maxY - card.frame.minY - card.frame.width)
        XCTAssertFalse(containsSpotifyGreen(text), "no Spotify mark under Home's card")
        assertNoArtworkCaption(app)
        attach("home-no-spotify-mark")

        // Elsewhere the mark is unchanged: Search's row carries it beside the same art.
        app.buttons["tab.search"].tap()
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("fixture\n")
        let row = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        // On a compact phone the source strip and Top Result push the row below the fold.
        reveal(row, in: app)
        waitUntil { self.color(at: CGPoint(x: row.frame.minX + 16, y: row.frame.midY)) == .crimson }
        let rowText = CGRect(x: row.frame.minX + 64, y: row.frame.minY, width: row.frame.width - 64,
                             height: row.frame.height)
        waitUntil { self.containsSpotifyGreen(rowText) }
        assertNoArtworkCaption(app)
        row.tap()

        // Playing it: the mini player carries Spotify's art, on Home too.
        app.buttons["tab.home"].tap()
        let title = app.staticTexts["miniPlayer.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let playPause = app.buttons["miniPlayer.playPause"]
        waitUntil { self.color(at: CGPoint(x: title.frame.minX - 30, y: playPause.frame.midY)) == .crimson }
        assertNoArtworkCaption(app)
        attach("home-playing-spotify-art")
    }

    // MARK: - Helpers

    /// Nothing on screen says where the artwork came from, in words or to VoiceOver.
    @MainActor
    private func assertNoArtworkCaption(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let says = NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@",
                               "artwork from spotify", "artwork from spotify")
        XCTAssertEqual(app.descendants(matching: .any).matching(says).count, 0, file: file, line: line)
    }

    private enum Hue {
        case crimson, other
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
    private func assertNoKeyboard(_ app: XCUIApplication, _ message: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        // Give a keyboard that was going to come up time to.
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        let keyboard = app.keyboards.firstMatch
        let deadline = Date.now.addingTimeInterval(4)
        while keyboard.exists, Date.now < deadline {
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTAssertFalse(keyboard.exists, message, file: file, line: line)
    }

    /// Scrolls until `element` sits wholly between the pinned field (or the navigation bar) and the mini player or
    /// the keyboard, whichever is higher.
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
                // Not built yet: search in long strides.
                distance = (attempt < 15 ? -2 : 2) * step
            } else if frame.minY < area.minY {
                distance = min(step, area.minY - frame.minY + 24)
            } else {
                distance = -min(step, frame.maxY - area.maxY + 24)
            }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            // In the list's leading margin: at the trailing edge a long list's scroll bar takes the drag and scrubs.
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
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date.now.addingTimeInterval(8)
        while Date.now < deadline {
            if condition() { return }
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTFail("condition not met", file: file, line: line)
    }

    /// The screen's pixels in `rect` (points), as RGBA rows.
    @MainActor
    private func pixels(in rect: CGRect) -> (bytes: [UInt8], count: Int)? {
        let image = XCUIScreen.main.screenshot().image
        guard let cgImage = image.cgImage, image.size.width > 0 else { return nil }
        let scale = CGFloat(cgImage.width) / image.size.width
        let area = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale,
                          height: rect.height * scale).integral
            .intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard !area.isEmpty, let cropped = cgImage.cropping(to: area) else { return nil }
        let width = cropped.width, height = cropped.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (bytes, width * height) : nil
    }

    /// Whether the Spotify mark's green (#1ED760) shows in `rect`: a handful of pixels, so antialiasing alone
    /// doesn't count.
    @MainActor
    private func containsSpotifyGreen(_ rect: CGRect) -> Bool {
        guard let found = pixels(in: rect) else { return false }
        var green = 0
        for index in 0..<found.count {
            let bytes = found.bytes
            let (red, g, blue) = (Int(bytes[index * 4]), Int(bytes[index * 4 + 1]), Int(bytes[index * 4 + 2]))
            if red < 110, g > 160, blue < 150, g - red > 80 {
                green += 1
            }
        }
        return green >= 12
    }

    @MainActor
    private func color(at point: CGPoint) -> Hue {
        guard let bytes = pixels(in: CGRect(x: point.x, y: point.y, width: 1, height: 1))?.bytes else { return .other }
        let (red, green, blue) = (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
        return red > 180 && green < 70 && blue > 30 && blue < 110 ? .crimson : .other
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "search-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
