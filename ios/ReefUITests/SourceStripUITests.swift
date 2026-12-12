import XCTest

/// Search's source picker with every source the app knows (`-ReefUITestFixtures -ReefUITestAllSources`): one pinned
/// button names the source, its menu lists them all by name with the current one checked, a picked source searches the
/// same query on its own provider, and the picker and the filter chips stay inside the window. Screenshots are attached
/// for visual review of the logos and clipping.
final class SourceStripUITests: XCTestCase {
    private static let keys = ["yt", "mc", "nd", "js", "sp", "ap", "bg", "ml", "gn", "sc", "am", "dz", "qb", "td"]
    private static let names = [
        "yt": "YouTube", "mc": "Monochrome", "nd": "Library", "js": "JioSaavn", "sp": "Spotify", "ap": "Apple Music",
        "bg": "Bugs", "ml": "Melon", "gn": "Genie", "sc": "SoundCloud", "am": "Amazon Music", "dz": "Deezer",
        "qb": "Qobuz", "td": "TIDAL",
    ]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testThePickerListsEverySourceAndThePickedOneSearchesTheSameQuery() throws {
        XCUIDevice.shared.appearance = .light
        let app = launch()
        let picker = openSearch(app)
        let filters = app.descendants(matching: .any)["search.filters"].firstMatch
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(picker.value as? String, "YouTube, Default")
        // A thousandth of a point for CGRect rounding (43.99999999999997 is 44); no smaller target passes.
        XCTAssertGreaterThanOrEqual(picker.frame.width, 44 - 0.001)
        XCTAssertGreaterThanOrEqual(picker.frame.height, 44 - 0.001)
        XCTAssertFalse(app.descendants(matching: .any)["search.source.matched"].exists)
        assertInsideWindow(picker, app)
        // The filters run off the screen's trailing edge as they scroll, but never past it.
        XCTAssertGreaterThanOrEqual(filters.frame.minX, picker.frame.maxX)
        XCTAssertLessThanOrEqual(filters.frame.maxX, app.windows.firstMatch.frame.maxX)
        XCTAssertFalse(picker.frame.intersects(filters.frame), "the source and the filters are separate controls")
        attach(app, "sources-youtube")

        // Every source, by name, with only the current one checked.
        picker.tap()
        XCTAssertTrue(item(app, "td").waitForExistence(timeout: 5))
        attach(app, "sources-menu")
        for key in Self.keys {
            XCTAssertTrue(item(app, key).exists, "no \(key) in the menu")
            XCTAssertEqual(item(app, key).isSelected, key == "yt", key)
        }

        // TIDAL searches the query already there, without typing it again. Its results have no kinds to filter by.
        item(app, "td").tap()
        XCTAssertTrue(app.buttons["track.td:77640617"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(picker.value as? String, "TIDAL")
        XCTAssertEqual(query(app), "fixture")
        XCTAssertFalse(app.buttons["track.fixAAAAAAA1"].firstMatch.exists)
        XCTAssertFalse(filters.exists)
        XCTAssertFalse(app.descendants(matching: .any)["search.source.matched"].exists)
        attach(app, "sources-tidal")

        // A catalog source keeps its matched-audio note.
        picker.tap()
        XCTAssertTrue(item(app, "ml").waitForExistence(timeout: 5))
        XCTAssertTrue(item(app, "td").isSelected)
        XCTAssertFalse(item(app, "yt").isSelected)
        item(app, "ml").tap()
        XCTAssertTrue(app.buttons["track.ml:36101234"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(picker.value as? String, "Melon, Matched audio")
        XCTAssertEqual(query(app), "fixture")
        let note = app.descendants(matching: .any)["search.source.matched"].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertEqual(note.label, "Melon songs play as a matched recording from YouTube or Monochrome.")
        attach(app, "sources-melon")

        // Every other source searches its own provider for the same words.
        for (key, track) in [("sc", "sc:fixSC001"), ("am", "am:fixAM001"), ("dz", "dz:3135556"), ("js", "js:fixJS001"),
                             ("sp", "sp:4PTG3Z6ehGkBFwjybzWkR8"), ("mc", "mc:42"), ("yt", "fixAAAAAAA1")] {
            picker.tap()
            XCTAssertTrue(item(app, key).waitForExistence(timeout: 5), key)
            item(app, key).tap()
            XCTAssertTrue(app.buttons["track.\(track)"].firstMatch.waitForExistence(timeout: 10), key)
            XCTAssertEqual(query(app), "fixture")
        }
        XCTAssertTrue(filters.waitForExistence(timeout: 5), "YouTube's filters are back")
    }

    // MARK: - Helpers

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures", "-ReefUITestAllSources"]
        app.launch()
        return app
    }

    /// Searches "fixture" and answers the source picker's button.
    @MainActor
    private func openSearch(_ app: XCUIApplication) -> XCUIElement {
        app.tabBars.buttons["Search"].tap()
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("fixture\n")
        let picker = app.buttons["search.source"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        return picker
    }

    /// A source in the open menu ("Library" is a tab too, so only the menu's own list is looked in).
    @MainActor
    private func item(_ app: XCUIApplication, _ key: String) -> XCUIElement {
        app.collectionViews.buttons[Self.names[key] ?? key].firstMatch
    }

    @MainActor
    private func query(_ app: XCUIApplication) -> String? {
        app.descendants(matching: .any)["search.field"].firstMatch.value as? String
    }

    /// The element sits inside the window's width, clear of its edges.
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
}
