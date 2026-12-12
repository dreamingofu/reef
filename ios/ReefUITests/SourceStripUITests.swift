import XCTest

/// The Search source strip on a current server and on an older one that still lists all 14 sources
/// (`-ReefUITestAllSources`): exactly the four providers, the default picked and spoken, a picked source searched on
/// its own provider, and the strip and filter chips kept inside the window. Screenshots are attached for visual review.
final class SourceStripUITests: XCTestCase {
    private static let keys = ["yt", "sc", "sp", "ap"]
    private static let names = ["yt": "YouTube", "sc": "SoundCloud", "sp": "Spotify", "ap": "Apple Music"]
    private static let catalog: Set<String> = ["sp", "ap"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTheFourProvidersAreOfferedAndThePickedOneSearchesItsProvider() throws {
        XCUIDevice.shared.appearance = .light
        for arguments in [[], ["-ReefUITestAllSources"]] {
            let app = launch(arguments)
            let strip = openSearch(app)
            XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
            attach(app, arguments.isEmpty ? "light-strip" : "light-strip-older-server")

            let offered = strip.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'search.source.'"))
            XCTAssertEqual(offered.allElementsBoundByIndex.map(\.identifier), Self.keys.map { "search.source.\($0)" })
            for key in Self.keys {
                let button = app.buttons["search.source.\(key)"].firstMatch
                XCTAssertEqual(button.label, Self.names[key])
                let value = button.value as? String ?? ""
                XCTAssertEqual(value.contains("Default"), key == "yt", "\(key): \(value)")
                XCTAssertEqual(value.contains("Matched audio"), Self.catalog.contains(key), "\(key): \(value)")
                XCTAssertEqual(button.isSelected, key == "yt", key)
                XCTAssertGreaterThanOrEqual(button.frame.width, 44, key)
                XCTAssertGreaterThanOrEqual(button.frame.height, 44, key)
            }
            XCTAssertEqual(app.staticTexts["search.source.current"].label, "Source: YouTube, Default")
            XCTAssertFalse(app.descendants(matching: .any)["search.source.matched"].exists)
            assertInsideWindow(strip, app)
            assertInsideWindow(app.descendants(matching: .any)["search.filters"].firstMatch, app)

            let soundCloud = reveal("sc", in: strip, app)
            soundCloud.tap()
            XCTAssertTrue(app.buttons["track.sc:fixSC001"].firstMatch.waitForExistence(timeout: 10))
            waitUntil { soundCloud.isSelected }
            XCTAssertFalse(app.buttons["search.source.yt"].firstMatch.isSelected)
            XCTAssertEqual(app.staticTexts["search.source.current"].label, "Source: SoundCloud")
            XCTAssertFalse(app.descendants(matching: .any)["search.source.matched"].exists)

            // A catalog source keeps its matched-audio note.
            reveal("ap", in: strip, app).tap()
            XCTAssertTrue(app.buttons["track.ap:1440857781"].firstMatch.waitForExistence(timeout: 10))
            let note = app.descendants(matching: .any)["search.source.matched"].firstMatch
            XCTAssertTrue(note.waitForExistence(timeout: 5))
            XCTAssertEqual(note.label, "Apple Music songs play as a matched recording from YouTube.")
            attach(app, arguments.isEmpty ? "light-apple-music" : "light-apple-music-older-server")
        }
    }

    // MARK: - Helpers

    @MainActor
    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures"] + arguments
        app.launch()
        return app
    }

    /// Searches "fixture" and answers the strip once YouTube's results are in.
    @MainActor
    private func openSearch(_ app: XCUIApplication) -> XCUIElement {
        app.tabBars.buttons["Search"].tap()
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("fixture\n")
        XCTAssertTrue(app.staticTexts["search.source.current"].waitForExistence(timeout: 10))
        let strip = app.descendants(matching: .any)["search.source"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 5))
        return strip
    }

    /// Swipes the strip sideways, toward the source, until a tap on its button lands inside the strip (the last
    /// source, at the end of the strip, sits wholly inside).
    @MainActor
    private func reveal(_ key: String, in strip: XCUIElement, _ app: XCUIApplication,
                        file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let button = app.buttons["search.source.\(key)"].firstMatch
        let reachable = { button.isHittable && (strip.frame.minX...strip.frame.maxX).contains(button.frame.midX) }
        for _ in 0..<12 where !reachable() {
            if button.frame.midX > strip.frame.maxX { strip.swipeLeft() } else { strip.swipeRight() }
        }
        XCTAssertTrue(reachable(), "\(key) \(button.frame) not reachable in \(strip.frame)", file: file, line: line)
        if key == Self.keys.last {
            strip.swipeLeft()
            XCTAssertTrue(strip.frame.insetBy(dx: -1, dy: -1).contains(button.frame),
                          "\(key) \(button.frame) outside \(strip.frame)", file: file, line: line)
        }
        return button
    }

    /// The element sits inside the window's width, with the list's side margins.
    @MainActor
    private func assertInsideWindow(_ element: XCUIElement, _ app: XCUIApplication,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch.frame
        let frame = element.frame
        XCTAssertGreaterThanOrEqual(frame.minX, window.minX + 8, "\(frame) in \(window)", file: file, line: line)
        XCTAssertLessThanOrEqual(frame.maxX, window.maxX - 8, "\(frame) in \(window)", file: file, line: line)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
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
