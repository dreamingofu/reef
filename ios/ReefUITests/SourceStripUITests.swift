import XCTest

/// Search's source picker on a current server and on an older one that still lists all 14 sources
/// (`-ReefUITestAllSources`): one pinned button names the source, its menu lists exactly the four providers by name with
/// the current one checked, a picked source searches the same query on its own provider, and the picker and the filter
/// chips stay inside the window. Screenshots are attached for visual review of the logos and clipping.
final class SourceStripUITests: XCTestCase {
    private static let keys = ["yt", "sc", "sp", "ap"]
    private static let names = ["yt": "YouTube", "sc": "SoundCloud", "sp": "Spotify", "ap": "Apple Music"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTheFourProvidersAreOfferedAndThePickedOneSearchesItsProvider() throws {
        XCUIDevice.shared.appearance = .light
        for arguments in [[], ["-ReefUITestAllSources"]] {
            let app = launch(arguments)
            let suffix = arguments.isEmpty ? "" : "-older-server"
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
            attach(app, "sources-youtube" + suffix)

            // Exactly the four providers, by name and in order, with only the current one checked.
            picker.tap()
            XCTAssertTrue(item(app, "ap").waitForExistence(timeout: 5))
            attach(app, "sources-menu" + suffix)
            let menu = app.collectionViews.containing(.button, identifier: "Apple Music").firstMatch
            XCTAssertEqual(menu.buttons.allElementsBoundByIndex.map(\.label), Self.keys.compactMap { Self.names[$0] })
            for key in Self.keys {
                XCTAssertEqual(item(app, key).isSelected, key == "yt", key)
            }

            // SoundCloud searches the query already there, without typing it again. Its results have no kinds to filter by.
            item(app, "sc").tap()
            XCTAssertTrue(app.buttons["track.sc:fixSC001"].firstMatch.waitForExistence(timeout: 10))
            XCTAssertEqual(picker.value as? String, "SoundCloud")
            XCTAssertEqual(query(app), "fixture")
            XCTAssertFalse(app.buttons["track.fixAAAAAAA1"].firstMatch.exists)
            XCTAssertFalse(filters.exists)
            XCTAssertFalse(app.descendants(matching: .any)["search.source.matched"].exists)
            attach(app, "sources-soundcloud" + suffix)

            // A catalog source keeps its matched-audio note.
            for (key, track) in [("ap", "ap:1440857781"), ("sp", "sp:4PTG3Z6ehGkBFwjybzWkR8")] {
                let name = try XCTUnwrap(Self.names[key])
                picker.tap()
                XCTAssertTrue(item(app, key).waitForExistence(timeout: 5), key)
                XCTAssertFalse(item(app, "yt").isSelected)
                XCTAssertEqual(item(app, "sc").isSelected, key == "ap", "the last one picked is the one checked")
                item(app, key).tap()
                XCTAssertTrue(app.buttons["track.\(track)"].firstMatch.waitForExistence(timeout: 10), key)
                XCTAssertEqual(picker.value as? String, "\(name), Matched audio")
                XCTAssertEqual(query(app), "fixture")
                let note = app.descendants(matching: .any)["search.source.matched"].firstMatch
                XCTAssertTrue(note.waitForExistence(timeout: 5))
                XCTAssertEqual(note.label, "\(name) songs play as a matched recording from YouTube.")
                attach(app, "sources-\(key)" + suffix)
            }

            // And back to YouTube.
            picker.tap()
            XCTAssertTrue(item(app, "yt").waitForExistence(timeout: 5))
            item(app, "yt").tap()
            XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
            XCTAssertEqual(query(app), "fixture")
            XCTAssertTrue(filters.waitForExistence(timeout: 5), "YouTube's filters are back")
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
