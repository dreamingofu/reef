import XCTest

/// Spotify artwork in the fixture app. With `-ReefUITestSpotifyArtwork` the fixture answers lookups and serves
/// Spotify images in colours no fixture cover has (crimson songs, blue albums, orange artists), so the pixels say
/// which art shows: search rows and cards, album pages, the mini player and Now Playing take Spotify art without a word
/// about where it came from (only their menus open the match in Spotify), while a miss or an image that doesn't decode keeps the server's cover, and an artist known by page id
/// keeps the server's own photo (a name alone never replaces it). Without the
/// flag the fixture server has no such route (a server from before it): every cover stays as it was.
final class SpotifyArtworkUITests: XCTestCase {
    private enum Hue: String {
        case crimson, blue, orange, other
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testSpotifyArtShowsWithoutACaptionAndTheCoverStaysOtherwise() throws {
        let app = launch(spotify: true)
        app.buttons["tab.search"].tap()
        search(app, "fixture")

        // A match: Spotify's image.
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        waitUntil { self.leadingArt(of: tide) == .crimson }
        // No confident match, and a match whose image doesn't decode: the server's cover.
        for id in ["fixAAAAAAA2", "fixAAAAAAA3"] {
            let row = app.buttons["track.\(id)"].firstMatch
            revealAbovePlayer(row, in: app)
            XCTAssertEqual(leadingArt(of: row), .other, id)
        }
        let artistRow = app.buttons["card.UCfixtureartist000000001"].firstMatch
        revealAbovePlayer(artistRow, in: app)
        // The photo that came with the artist's id, not Spotify's portrait of the same name.
        XCTAssertEqual(leadingArt(of: artistRow), .other)
        let albumRow = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(albumRow, in: app)
        waitUntil { self.leadingArt(of: albumRow) == .blue }
        assertNoArtworkCaption(app)
        attach(app, "search")

        // The album page: Spotify's cover, and the name right under it (12 points), no row between them.
        albumRow.tap()
        let albumTitle = app.staticTexts["page.title"]
        XCTAssertTrue(albumTitle.waitForExistence(timeout: 10))
        let middle = app.windows.firstMatch.frame.midX
        waitUntil { self.hue(atScreen: CGPoint(x: middle, y: albumTitle.frame.minY - 120), in: app) == .blue }
        XCTAssertEqual(hue(atScreen: CGPoint(x: middle, y: albumTitle.frame.minY - 26), in: app), .blue)
        assertNoArtworkCaption(app)
        attach(app, "album")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // The artist page: the same photo.
        artistRow.tap()
        XCTAssertTrue(app.staticTexts["Popular"].waitForExistence(timeout: 10))
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        assertNoArtworkCaption(app)
        let name = app.staticTexts["page.title"].frame
        // The portrait fills the width behind the name.
        XCTAssertEqual(hue(atScreen: CGPoint(x: name.midX, y: name.minY - 60), in: app), .other)
        attach(app, "artist")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Playing it: the mini player and Now Playing take the same art; the song and its audio are unchanged.
        revealAbovePlayer(tide, in: app)
        tide.tap()
        let title = app.staticTexts["miniPlayer.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        waitUntil { title.label == "Fixture Tide" }
        let playPause = app.buttons["miniPlayer.playPause"]
        // The mini player's art sits just before its title.
        waitUntil { self.hue(atScreen: CGPoint(x: title.frame.minX - 30, y: playPause.frame.midY), in: app) == .crimson }
        assertNoArtworkCaption(app)
        attach(app, "mini player")
        title.tap()
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["nowPlaying.title"].label, "Fixture Tide")
        // The cover sits as close over the song's name as any other cover does (37 points here: the cover is centred in
        // what the controls leave). A row between them would push it up out of the second sample.
        let playing = app.staticTexts["nowPlaying.title"]
        waitUntil { self.hue(atScreen: CGPoint(x: middle, y: playing.frame.minY - 150), in: app) == .crimson }
        XCTAssertEqual(hue(atScreen: CGPoint(x: middle, y: playing.frame.minY - 42), in: app), .crimson)
        assertNoArtworkCaption(app)
        // A YouTube song is still a YouTube song: no catalog "matched audio" line appears because of Spotify art.
        XCTAssertFalse(app.descendants(matching: .any)["nowPlaying.matchedAudio"].exists)
        attach(app, "now playing")
    }

    /// The menu of a song with Spotify's art still opens the match there, as a plain item under no heading.
    @MainActor
    func testTheMenuOpensTheMatchInSpotifyWithoutNamingTheArtwork() throws {
        let app = launch(spotify: true)
        app.buttons["tab.search"].tap()
        search(app, "fixture")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        waitUntil { self.leadingArt(of: tide) == .crimson }
        tide.press(forDuration: 1.2)
        let open = app.descendants(matching: .any)["Open in Spotify"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        assertNoArtworkCaption(app)
        attach(app, "menu")
    }

    @MainActor
    func testAServerWithoutSpotifyArtworkKeepsEveryCover() throws {
        let app = launch(spotify: false)
        app.buttons["tab.search"].tap()
        search(app, "fixture")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        // Give a lookup time to land, if one were going to.
        RunLoop.current.run(until: .now.addingTimeInterval(1.5))
        XCTAssertEqual(leadingArt(of: tide), .other)
        let albumRow = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(albumRow, in: app)
        XCTAssertEqual(leadingArt(of: albumRow), .other)
        albumRow.tap()
        XCTAssertTrue(app.staticTexts["page.title"].waitForExistence(timeout: 10))
        RunLoop.current.run(until: .now.addingTimeInterval(1))
        assertNoArtworkCaption(app)
        attach(app, "no spotify route")
    }

    // MARK: - Helpers

    /// Nothing on screen says where the artwork came from, in words or to VoiceOver.
    @MainActor
    private func assertNoArtworkCaption(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let says = NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@",
                               "artwork from spotify", "artwork from spotify")
        let found = app.descendants(matching: .any).matching(says)
        XCTAssertEqual(found.count, 0, found.firstMatch.exists ? found.firstMatch.debugDescription : "",
                       file: file, line: line)
    }

    @MainActor
    private func launch(spotify: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures"] + (spotify ? ["-ReefUITestSpotifyArtwork"] : [])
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

    /// The colour of a row's art: its leading square, sampled a little in from the row's leading edge.
    @MainActor
    private func leadingArt(of row: XCUIElement) -> Hue {
        let frame = row.frame
        return hue(atScreen: CGPoint(x: frame.minX + 16, y: frame.midY), in: XCUIApplication())
    }

    /// The colour at a point of the screen, in points.
    @MainActor
    private func hue(atScreen point: CGPoint, in app: XCUIApplication) -> Hue {
        let image = XCUIScreen.main.screenshot().image
        guard let cgImage = image.cgImage, image.size.width > 0 else { return .other }
        let scale = CGFloat(cgImage.width) / image.size.width
        let x = Int(point.x * scale), y = Int(point.y * scale)
        guard x >= 0, y >= 0, x < cgImage.width, y < cgImage.height,
              let cropped = cgImage.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))
        else { return .other }
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return .other }
        let (red, green, blue) = (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
        if red > 180, green < 70, blue > 30, blue < 110 { return .crimson }
        if red < 60, green < 120, blue > 200 { return .blue }
        if red > 200, green > 100, green < 180, blue < 60 { return .orange }
        return .other
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "spotify-artwork-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Scrolls until `element` sits wholly between the navigation bar and the mini player.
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
            let distance: CGFloat
            if frame.isEmpty {
                distance = attempt < 15 ? -step : step
            } else if frame.minY < area.minY {
                distance = min(step, area.minY - frame.minY + 24)
            } else {
                distance = -min(step, frame.maxY - area.maxY + 24)
            }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            // In the page's leading margin: at the trailing edge a long page's scroll bar takes the drag and scrubs.
            let x = area.minX + 24
            origin.withOffset(CGVector(dx: x, dy: area.midY - distance / 2))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x, dy: area.midY + distance / 2)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTFail("not wholly between the bar and the mini player: \(element)", file: file, line: line)
    }

    @MainActor
    private func visibleArea(_ app: XCUIApplication) -> CGRect {
        let window = app.windows.firstMatch.frame
        let bar = app.navigationBars.firstMatch
        var top = bar.exists ? bar.frame.maxY : window.minY + 60
        // Search pins its field, source and filter over the results.
        for id in ["search.field", "search.source", "search.filters", "home.filter.all", "library.category.songs"] {
            let pinned = app.descendants(matching: .any)[id].firstMatch
            if pinned.exists, pinned.isHittable { top = max(top, pinned.frame.maxY + 8) }
        }
        let player = app.buttons["miniPlayer.playPause"]
        let bottom = player.exists ? player.frame.minY - 8 : window.maxY - 100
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
}
