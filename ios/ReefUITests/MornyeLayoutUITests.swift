import XCTest

/// The app's own layout, on fixtures: Home's header, current-track card and shortcuts, Library's chips, filter and
/// layout, and the Settings tab.
/// The screenshot test runs under a light system appearance, checks that every main screen is dark anyway, and
/// attaches a capture of each for visual review.
final class MornyeLayoutUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testContinueListeningResumesTheSameTrackAndOpensThePlayer() throws {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Quick picks"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["home.continue"].exists, "nothing is queued yet")
        let album = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(album, in: app)
        album.tap()
        XCTAssertTrue(app.staticTexts["page.title"].waitForExistence(timeout: 10))
        let deepTwo = app.buttons["track.fixALBUM002"].firstMatch
        revealAbovePlayer(deepTwo, in: app)
        deepTwo.tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Playing")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        let card = app.buttons["home.continue"]
        scrollTo(card, in: app, up: false)
        XCTAssertTrue(card.label.contains("Deep Two"))
        let resume = app.buttons["home.continue.playPause"]
        XCTAssertEqual(resume.label, "Pause")
        resume.tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Paused")
        XCTAssertEqual(resume.label, "Resume")
        resume.tap()
        // The same track picks up again: nothing replaced the queue.
        assertMiniPlayer(app, title: "Deep Two", status: "Playing")

        card.tap()
        let title = app.staticTexts["nowPlaying.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Deep Two")
        app.buttons["Done"].tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Playing")
    }

    @MainActor
    func testHomeSearchPillOpensSearchWithItsFieldFocused() throws {
        let app = launch()
        let pill = app.buttons["home.search"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10))
        pill.tap()
        XCTAssertTrue(app.tabBars.buttons["Search"].isSelected)
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // Typed straight away, without tapping the field: typeText fails unless the field already has the
        // keyboard focus.
        field.typeText("Tide\n")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testHomeSearchReturnsSearchToItsFocusedFieldFromADetailPageAndAgain() throws {
        let app = launch()
        app.tabBars.buttons["Search"].tap()
        search(app, "Tide")
        let artist = app.buttons["card.UCfixtureartist000000001"].firstMatch
        XCTAssertTrue(artist.waitForExistence(timeout: 10))
        artist.tap()
        XCTAssertTrue(app.staticTexts["Top Songs"].waitForExistence(timeout: 10))

        app.tabBars.buttons["Home"].tap()
        app.buttons["home.search"].tap()
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Top Songs"].exists, "Search is back on its first page")
        // No tap on the field: typeText fails unless it already has the keyboard focus.
        replaceText(in: field, with: "Current")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA2"].firstMatch.waitForExistence(timeout: 10))

        // Again, with Search's query still there.
        app.tabBars.buttons["Home"].tap()
        app.buttons["home.search"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        replaceText(in: field, with: "Tide")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testPlayerControlsTakeTapsAcrossTheirWhole44PointFrames() throws {
        let app = launch()
        app.tabBars.buttons["Search"].tap()
        search(app, "Tide")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        tide.tap()
        for id in ["miniPlayer.playPause"] {
            let frame = app.buttons[id].frame
            // A thousandth of a point for CGRect rounding (43.99999999999994 is 44); no smaller target passes.
            XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 44 - 0.001, id)
        }
        app.staticTexts["miniPlayer.title"].tap()
        let shuffle = app.buttons["nowPlaying.shuffle"]
        XCTAssertTrue(shuffle.waitForExistence(timeout: 5))
        for id in ["nowPlaying.shuffle", "nowPlaying.repeat", "nowPlaying.playPause", "nowPlaying.next",
                   "nowPlaying.like"] {
            let frame = app.buttons[id].frame
            // A thousandth of a point for CGRect rounding (43.99999999999994 is 44); no smaller target passes.
            XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 44 - 0.001, id)
        }
        // A tap near the frame's corner, well off the glyph, still toggles it.
        XCTAssertEqual(shuffle.value as? String, "Off")
        shuffle.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.08)).tap()
        waitUntil { shuffle.value as? String == "On" }
        let repeatButton = app.buttons["nowPlaying.repeat"]
        repeatButton.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.92)).tap()
        waitUntil { repeatButton.value as? String == "All" }
        app.buttons["Done"].tap()
    }

    @MainActor
    func testShortcutsOpenTheirPagesAndShuffleLikedPlaysTheLikedSongs() throws {
        let app = launch()
        let liked = app.buttons["home.shortcut.liked"]
        XCTAssertTrue(liked.waitForExistence(timeout: 10))
        liked.tap()
        XCTAssertTrue(app.navigationBars["Liked Songs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["track.fixLIKE0001"].firstMatch.waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.buttons["home.shortcut.kept"].tap()
        XCTAssertTrue(app.navigationBars["Kept Songs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["track.fixKEPT0001"].firstMatch.waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.buttons["home.shortcut.settings"].tap()
        XCTAssertTrue(app.textFields["server.address"].waitForExistence(timeout: 10))
        app.buttons["settings.done"].tap()

        let shuffle = app.buttons["home.shortcut.shuffleLiked"]
        waitUntil { shuffle.isEnabled }
        shuffle.tap()
        assertMiniPlayer(app, title: "Liked Fixture", status: "Playing")
        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(app.buttons["nowPlaying.shuffle"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["nowPlaying.shuffle"].value as? String, "On")
        app.buttons["Done"].tap()
    }

    @MainActor
    func testLibraryChipsFilterAndLayoutShowTheRealLists() throws {
        let app = launch()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.buttons["library.liked"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["playlist.a1b2c3d4"].exists)

        app.buttons["library.category.songs"].tap()
        let likedSong = app.buttons["track.fixLIKE0001"].firstMatch
        let keptSong = app.buttons["track.fixKEPT0001"].firstMatch
        XCTAssertTrue(likedSong.waitForExistence(timeout: 10))
        XCTAssertTrue(keptSong.exists)
        XCTAssertFalse(app.buttons["playlist.a1b2c3d4"].exists, "Songs shows songs only")
        XCTAssertEqual(app.buttons["library.category.songs"].label, "Songs", "the count is on the summary")
        XCTAssertTrue(app.buttons["library.category.songs"].isSelected)
        XCTAssertEqual(app.staticTexts["library.summary"].label, "2 songs")

        let field = app.textFields["library.search"]
        field.tap()
        field.typeText("Kept")
        waitUntil { !likedSong.exists }
        XCTAssertTrue(keptSong.exists)
        XCTAssertEqual(app.staticTexts["library.summary"].label, "1 song")
        app.buttons["Clear"].tap()
        waitUntil { likedSong.exists }

        // One control holds the order and the layout, and says what they are.
        let options = app.buttons["library.viewOptions"].firstMatch
        XCTAssertEqual(options.label, "View options")
        XCTAssertEqual(options.value as? String, "Default Order, Grid")
        XCTAssertLessThan(likedSong.frame.minX + 60, keptSong.frame.minX, "side by side")
        options.tap()
        let list = app.collectionViews.buttons["List"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        XCTAssertTrue(app.collectionViews.buttons["Grid"].firstMatch.isSelected)
        XCTAssertTrue(app.collectionViews.buttons["Default Order"].firstMatch.isSelected)
        list.tap()
        waitUntil { options.value as? String == "Default Order, List" }
        waitUntil { likedSong.frame.maxY <= keptSong.frame.minY }
        XCTAssertTrue(app.buttons["track.more.fixLIKE0001"].firstMatch.exists)
        options.tap()
        let byName = app.collectionViews.buttons["Name"].firstMatch
        XCTAssertTrue(byName.waitForExistence(timeout: 5))
        XCTAssertTrue(list.isSelected)
        byName.tap()
        waitUntil { options.value as? String == "Name, List" }
        waitUntil { keptSong.frame.maxY <= likedSong.frame.minY }  // Kept before Liked

        app.buttons["library.category.artists"].tap()
        let artist = app.buttons["library.artist.name:library artist"]
        XCTAssertTrue(artist.waitForExistence(timeout: 5))
        artist.tap()
        XCTAssertTrue(app.navigationBars["Library Artist"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.buttons["library.category.playlists"].tap()
        XCTAssertTrue(app.buttons["playlist.a1b2c3d4"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["library.liked"].exists)
    }

    @MainActor
    func testTheSettingsTabIsTheSameSettingsWithoutADoneButton() throws {
        let app = launch()
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.textFields["server.address"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["settings.done"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["server.sources"].firstMatch.waitForExistence(timeout: 10))
        // No service connections: the screen ends with the server's status.
        for _ in 0..<3 {
            app.swipeUp()
        }
        let connections = NSPredicate(format: "identifier BEGINSWITH 'connection.' OR label == 'Services'")
        XCTAssertEqual(app.descendants(matching: .any).matching(connections).count, 0)
        // Leaving the tab and coming back keeps the app's player and the tab bar.
        app.tabBars.buttons["Home"].tap()
        XCTAssertTrue(app.staticTexts["Quick picks"].waitForExistence(timeout: 10))
    }

    /// The full player, opened from the mini player and from Home's card, closes back to the same song and queue.
    @MainActor
    func testThePlayerOpensAndClosesFromBothPlacesWithTheSameSongAndQueue() throws {
        let app = launch()
        app.tabBars.buttons["Search"].tap()
        search(app, "Tide")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        revealAbovePlayer(tide, in: app)
        tide.tap()
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")

        let title = app.staticTexts["nowPlaying.title"]
        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Fixture Tide")
        let queue = upcoming(app)
        app.buttons["Done"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")

        for tab in ["Library", "Settings", "Home"] {
            app.tabBars.buttons[tab].tap()
            assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")
        }
        app.buttons["home.continue"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Fixture Tide")
        XCTAssertEqual(upcoming(app), queue)
        // Pulled down this time, like any sheet: from its header to low on the screen.
        app.navigationBars["Now Playing"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")
        XCTAssertTrue(app.buttons["miniPlayer.playPause"].isHittable)
        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(upcoming(app), queue)
    }

    /// Captures of each main screen, attached to the result for visual review. The system is light: Reef stays dark.
    @MainActor
    func testCaptureMainScreensStayDarkUnderALightSystem() throws {
        XCUIDevice.shared.appearance = .light
        let app = launch()
        XCTAssertTrue(app.staticTexts["Quick picks"].waitForExistence(timeout: 10))
        captureDark(app, "home-empty")
        app.tabBars.buttons["Search"].tap()
        search(app, "Tide")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        captureDark(app, "search")
        // On a compact phone the song sits below the fold until it is scrolled to.
        revealAbovePlayer(tide, in: app)
        tide.tap()
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")
        captureDark(app, "search-playing")
        app.tabBars.buttons["Home"].tap()
        XCTAssertTrue(app.buttons["home.continue"].waitForExistence(timeout: 5))
        captureDark(app, "home")
        // The current track, every shortcut and the first two covers, captions and all, show above the player.
        let player = app.buttons["miniPlayer.playPause"].frame
        for id in ["home.search", "home.continue", "home.shortcut.shuffleLiked", "home.shortcut.liked",
                   "home.shortcut.kept", "home.shortcut.settings"] {
            XCTAssertGreaterThanOrEqual(app.buttons[id].frame.height, 44 - 0.001, id)
            XCTAssertLessThan(app.buttons[id].frame.maxY, player.minY, id)
        }
        for id in ["fixAAAAAAA1", "fixAAAAAAA2"] {
            let card = try XCTUnwrap(app.buttons.matching(identifier: "track.\(id)").allElementsBoundByIndex
                .first { $0.exists && $0.isHittable }, id)
            XCTAssertGreaterThan(card.frame.height, card.frame.width, "\(id)'s cover with its caption")
            XCTAssertLessThan(card.frame.maxY, player.minY, "\(id)'s caption is under the player")
        }
        // The album shelf draws its cards (it once laid out empty inside a nested lazy stack).
        let newRelease = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(newRelease, in: app)
        XCTAssertGreaterThan(newRelease.frame.height, 100)
        captureDark(app, "home-newReleases")
        newRelease.tap()
        XCTAssertTrue(app.staticTexts["page.title"].waitForExistence(timeout: 10))
        captureDark(app, "album")
        assertAbovePlayer(app, ["page.play", "page.shuffle", "track.fixALBUM001", "track.fixALBUM002",
                                "track.fixALBUM003"])
        // Its credit opens the artist: Top Songs, then the releases.
        app.buttons["Fixture Band"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Top Songs"].waitForExistence(timeout: 10))
        captureDark(app, "artist")
        assertAbovePlayer(app, ["page.play", "track.fixAAAAAAA1", "All Songs"])
        XCTAssertLessThan(app.staticTexts["Albums"].firstMatch.frame.maxY, app.buttons["miniPlayer.playPause"].frame.minY,
                          "the releases start on the first screen")
        app.buttons["All Songs"].tap()
        XCTAssertTrue(app.navigationBars["Playlist"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["track.fixWAVE0001"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "playlist-remote")
        assertAbovePlayer(app, ["page.play", "page.shuffle", "page.download", "track.fixWAVE0001", "track.fixWAVE0002"])
        for _ in 0..<3 { app.navigationBars.buttons.element(boundBy: 0).tap() }

        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.buttons["library.liked"].waitForExistence(timeout: 10))
        captureDark(app, "library")
        app.buttons["library.category.songs"].tap()
        XCTAssertTrue(app.buttons["track.fixLIKE0001"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "library-songs")
        app.buttons["library.viewOptions"].firstMatch.tap()
        XCTAssertTrue(app.collectionViews.buttons["List"].firstMatch.waitForExistence(timeout: 5))
        captureDark(app, "library-viewOptions")
        app.collectionViews.buttons["Grid"].firstMatch.tap()
        app.buttons["library.category.all"].tap()
        app.buttons["playlist.a1b2c3d4"].tap()
        XCTAssertTrue(app.navigationBars["Road Trip"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["track.fixKEPT0001"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "playlist-saved")
        assertAbovePlayer(app, ["page.play", "page.shuffle", "page.download", "track.fixAAAAAAA1", "track.fixAAAAAAA2",
                                "track.fixKEPT0001"])
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["library.newPlaylist"].tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        captureDark(app, "library-newPlaylist")
        app.alerts.buttons["Cancel"].tap()
        app.buttons["library.kept"].tap()
        XCTAssertTrue(app.buttons["track.fixKEPT0001"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "library-kept")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.textFields["server.address"].waitForExistence(timeout: 10))
        captureDark(app, "settings")
        app.tabBars.buttons["Home"].tap()
        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForExistence(timeout: 5))
        captureDark(app, "nowPlaying")
        assertPlayerFits(app)
        app.buttons["nowPlaying.queue"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["queue.current"].firstMatch.waitForExistence(timeout: 5))
        captureDark(app, "queue")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["nowPlaying.lyrics"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["First fixture line"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "lyrics")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        // A title and a credit that wrap to many lines take their room from the cover, not from the controls.
        for title in ["Fixture Current", "Fixture Undertow"] {
            app.buttons["nowPlaying.next"].tap()
            waitUntil { app.staticTexts["nowPlaying.title"].label.hasPrefix(title) }
        }
        captureDark(app, "nowPlaying-long")
        assertPlayerFits(app)
        app.buttons["nowPlaying.queue"].tap()
        XCTAssertTrue(app.buttons["queue.history.1"].waitForExistence(timeout: 5))
        captureDark(app, "queue-played")
        app.buttons["queue.history.0"].tap()
        app.navigationBars.buttons["Edit"].tap()
        captureDark(app, "queue-editing")
        app.navigationBars.buttons["Done"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["Done"].tap()
        // The app is still there, with its song, once the sheet has gone.
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForNonExistence(timeout: 5))
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")
        XCTAssertTrue(app.buttons["miniPlayer.playPause"].isHittable)
    }

    // MARK: - Helpers

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures"]
        app.launch()
        return app
    }

    @MainActor
    private func search(_ app: XCUIApplication, _ text: String) {
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(text + "\n")
    }

    /// Deletes the field's text and types `text` and Return, without tapping it first.
    @MainActor
    private func replaceText(in field: XCUIElement, with text: String) {
        let current = (field.value as? String) ?? ""
        let placeholder = field.placeholderValue ?? ""
        let count = current == placeholder ? 0 : current.count
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count) + text + "\n")
    }

    /// Each button sits whole between the navigation bar and the mini player, without scrolling.
    @MainActor
    private func assertAbovePlayer(_ app: XCUIApplication, _ ids: [String],
                                   file: StaticString = #filePath, line: UInt = #line) {
        let top = app.navigationBars.firstMatch.frame.maxY
        let bottom = app.buttons["miniPlayer.playPause"].frame.minY
        for id in ids {
            let frame = app.buttons.matching(identifier: id).allElementsBoundByIndex
                .first { $0.exists && $0.isHittable }?.frame ?? .null
            XCTAssertTrue(!frame.isNull && frame.minY >= top - 0.001 && frame.maxY <= bottom, "\(id) at \(frame)",
                          file: file, line: line)
        }
    }

    /// The player's timeline, transport, save controls, Lyrics and Queue are on its first screen.
    @MainActor
    private func assertPlayerFits(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch.frame
        for id in ["nowPlaying.playPause", "nowPlaying.next", "nowPlaying.like", "nowPlaying.lyrics", "nowPlaying.queue"] {
            XCTAssertTrue(window.contains(app.buttons[id].frame), "\(id) is off the first screen", file: file, line: line)
        }
        XCTAssertTrue(window.contains(app.sliders["Position"].frame), "the timeline is off the first screen",
                      file: file, line: line)
    }

    /// The queue's upcoming rows, read in the open player (which it returns to).
    @MainActor
    private func upcoming(_ app: XCUIApplication) -> [String] {
        app.buttons["nowPlaying.queue"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["queue.current"].firstMatch.waitForExistence(timeout: 5))
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'queue.upcoming.'"))
            .allElementsBoundByIndex.map(\.label)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["nowPlaying.queue"].waitForExistence(timeout: 5))
        return rows
    }

    /// Attaches the screen, after checking its page is dark: its leading margin, down the screen, is near black.
    @MainActor
    private func captureDark(_ app: XCUIApplication, _ name: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        RunLoop.current.run(until: .now.addingTimeInterval(0.6))  // transitions and covers settle
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let image = shot.image.cgImage else { return XCTFail("no screenshot", file: file, line: line) }
        for share in [0.3, 0.45, 0.6] {
            let point = CGRect(x: 3, y: Int(Double(image.height) * share), width: 1, height: 1)
            XCTAssertLessThan(brightness(image, at: point), 70, "\(name) isn't dark at \(point.origin)",
                              file: file, line: line)
        }
    }

    /// 0 (black) to 255, of one pixel.
    private func brightness(_ image: CGImage, at point: CGRect) -> Int {
        var pixel: [UInt8] = [255, 255, 255, 255]
        guard let cropped = image.cropping(to: point),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 255 }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])) / 3
    }

    /// Scrolls until `element` sits wholly between the navigation bar and the mini player, dragging toward it by part
    /// of a screen at a time (down or up, whichever side it is on; a lazy row not made yet is swept for down the page,
    /// then up). `isHittable` alone isn't enough: a row the player half covers still reports hittable, and a tap on its
    /// centre lands on the player.
    @MainActor
    private func revealAbovePlayer(_ element: XCUIElement, in app: XCUIApplication,
                                   file: StaticString = #filePath, line: UInt = #line) {
        _ = element.waitForExistence(timeout: 3)
        for attempt in 0..<30 {
            let area = visibleArea(app)
            let frame = element.exists ? element.frame : .null
            if !frame.isEmpty, frame.minY >= area.minY, frame.maxY <= area.maxY, element.isHittable {
                return
            }
            let step = area.height * 0.4
            let distance: CGFloat  // positive moves the content down
            if frame.isEmpty {
                distance = attempt < 15 ? -step : step
            } else if frame.minY < area.minY {
                distance = min(step, area.minY - frame.minY + 24)
            } else {
                distance = -min(step, frame.maxY - area.maxY + 24)
            }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = area.maxX - 12
            origin.withOffset(CGVector(dx: x, dy: area.midY - distance / 2))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x, dy: area.midY + distance / 2)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTFail("not wholly between the bar and the mini player: \(element)", file: file, line: line)
    }

    /// The part of the screen a tap can reach: under the navigation bar (or Search's pinned field and scope), above
    /// the mini player.
    @MainActor
    private func visibleArea(_ app: XCUIApplication) -> CGRect {
        let window = app.windows.firstMatch.frame
        let bar = app.navigationBars.firstMatch
        var top = bar.exists ? bar.frame.maxY : window.minY + 60
        for id in ["search.field", "search.source", "search.filters"] {
            let pinned = app.descendants(matching: .any)[id].firstMatch
            if pinned.exists, pinned.isHittable { top = max(top, pinned.frame.maxY + 8) }
        }
        let player = app.buttons["miniPlayer.playPause"]
        let bottom = player.exists ? player.frame.minY - 8 : window.maxY - 100
        return CGRect(x: window.minX, y: top, width: window.width, height: max(80, bottom - top))
    }

    /// Swipes until `element` is on screen (bounded).
    @MainActor
    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication, up: Bool = true,
                          file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<12 where !(element.exists && element.isHittable) {
            if up { app.swipeUp() } else { app.swipeDown() }
        }
        XCTAssertTrue(element.exists && element.isHittable, "not reachable: \(element)", file: file, line: line)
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

    @MainActor
    private func assertMiniPlayer(_ app: XCUIApplication, title: String, status: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let titleText = app.staticTexts["miniPlayer.title"]
        let statusText = app.staticTexts["miniPlayer.status"]
        XCTAssertTrue(titleText.waitForExistence(timeout: 5), file: file, line: line)
        let deadline = Date.now.addingTimeInterval(5)
        while Date.now < deadline {
            if titleText.label == title, statusText.label == status { return }
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTFail("mini player shows \(titleText.label) / \(statusText.label)", file: file, line: line)
    }
}
