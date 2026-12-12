import XCTest

/// The app's own layout, on fixtures: the mini player, Home's shortcuts, Your Library's chips, search, order and layout,
/// the player's way in and out, and Settings.
/// The screenshot test runs under a light system appearance, checks that every main screen is dark anyway, and
/// attaches a capture of each for visual review.
final class MornyeLayoutUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTheMiniPlayerResumesTheSameTrackAndOpensThePlayer() throws {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["miniPlayer.playPause"].exists, "nothing is queued yet")
        let album = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(album, in: app)
        album.tap()
        XCTAssertTrue(app.staticTexts["page.title"].waitForExistence(timeout: 10))
        let deepTwo = app.buttons["track.fixALBUM002"].firstMatch
        revealAbovePlayer(deepTwo, in: app)
        deepTwo.tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Playing")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Inset, right above the strip.
        let window = app.windows.firstMatch.frame
        let resume = app.buttons["miniPlayer.playPause"]
        XCTAssertEqual(resume.frame.maxX, window.maxX - 12, accuracy: 2, "Play is at the far right")
        XCTAssertLessThanOrEqual(resume.frame.maxY, app.buttons["tab.home"].frame.minY)
        XCTAssertEqual(resume.label, "Pause")
        resume.tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Paused")
        XCTAssertEqual(resume.label, "Play")
        resume.tap()
        // The same track picks up again: nothing replaced the queue.
        assertMiniPlayer(app, title: "Deep Two", status: "Playing")

        app.staticTexts["miniPlayer.title"].tap()
        let title = app.staticTexts["nowPlaying.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Deep Two")
        app.buttons["Done"].tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Playing")

        // A swipe to the left: the next song of the same queue.
        let words = app.staticTexts["miniPlayer.title"].frame
        let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: words.minX + 170, dy: words.maxY))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: -150, dy: 0)))
        assertMiniPlayer(app, title: "Deep Three", status: "Playing")
    }

    @MainActor
    func testHomeHeaderLeavesSearchToTheBottomTab() throws {
        let app = launch()
        XCTAssertTrue(app.buttons["home.filter.artists"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["home.filter.all"].isSelected)
        XCTAssertTrue(app.buttons["settings.open"].firstMatch.isHittable)
        XCTAssertFalse(app.buttons["home.search"].exists)
        XCTAssertFalse(app.buttons["home.empty.search"].exists)
        app.buttons["tab.search"].tap()
        XCTAssertTrue(app.buttons["tab.search"].isSelected)
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["search.browse.0"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.keyboards.count, 0)
        field.tap()
        field.typeText("Tide\n")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testFindMusicReturnsToTheFocusedFieldFromADetailPageAndAgain() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures", "-ReefUITestNewListener"]
        app.launch()
        app.buttons["tab.search"].tap()
        search(app, "Tide")
        let artist = app.buttons["card.UCfixtureartist000000001"].firstMatch
        XCTAssertTrue(artist.waitForExistence(timeout: 10))
        artist.tap()
        XCTAssertTrue(app.staticTexts["Popular"].waitForExistence(timeout: 10))

        app.buttons["tab.home"].tap()
        XCTAssertTrue(app.buttons["home.empty.search"].waitForExistence(timeout: 5))
        app.buttons["home.empty.search"].tap()
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Popular"].exists, "Search is back on its first page")
        // No tap on the field: typeText fails unless it already has the keyboard focus.
        replaceText(in: field, with: "Current")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA2"].firstMatch.waitForExistence(timeout: 10))

        // Again, with Search's query still there.
        app.buttons["tab.home"].tap()
        XCTAssertTrue(app.buttons["home.empty.search"].waitForExistence(timeout: 5))
        app.buttons["home.empty.search"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        replaceText(in: field, with: "Tide")
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    func testPlayerControlsTakeTapsAcrossTheirWhole44PointFrames() throws {
        let app = launch()
        app.buttons["tab.search"].tap()
        search(app, "Tide")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        tide.tap()
        for id in ["miniPlayer.playPause", "miniPlayer.like"] {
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
    func testPersonalHomeGridRecentsAndQueue() throws {
        let app = launch()
        let showAll = app.buttons["home.recents.all"]
        XCTAssertTrue(showAll.waitForExistence(timeout: 10))
        let playlist = app.buttons["home.tile.playlist.a1b2c3d4"]
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        let recent = app.buttons["recent.fixHEARD001"]
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["home.tile.album.MPREfixturealbum01"].exists)
        XCTAssertTrue(app.buttons["home.tile.artist.UCfixtureartist000000001"].exists)
        captureDark(app, "personal-top")
        playlist.tap()
        XCTAssertTrue(app.navigationBars["Road Trip"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        revealAbovePlayer(showAll, in: app)
        showAll.tap()
        let recents = app.navigationBars["Recents"]
        XCTAssertTrue(recents.waitForExistence(timeout: 5))
        let first = app.buttons["track.fixHEARD001"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "track.fixHEARD001").count, 1)
        XCTAssertLessThan(first.frame.minY, app.buttons["track.fixHEARD002"].frame.minY)
        XCTAssertFalse(app.buttons["track.fixHIDDEN01"].exists)
        XCTAssertFalse(app.buttons["track.fixNOTFOR01"].exists)
        captureDark(app, "personal-recents")
        app.buttons["track.more.fixHEARD001"].tap()
        let go = app.buttons["Go to Album"]
        XCTAssertTrue(go.waitForExistence(timeout: 5))
        go.tap()
        XCTAssertTrue(app.navigationBars["Fixture Deep"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(recents.waitForExistence(timeout: 5))
        let last = app.buttons["track.fixHEARD010"]
        revealAbovePlayer(last, in: app)
        last.tap()
        assertMiniPlayer(app, title: "Last Boat", status: "Playing")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        revealAbovePlayer(showAll, in: app)
        showAll.tap()
        XCTAssertTrue(recents.waitForExistence(timeout: 5))
        app.buttons["tab.home"].tap()
        XCTAssertTrue(recents.waitForNonExistence(timeout: 5))
        revealAbovePlayer(recent, in: app)
        recent.tap()
        assertMiniPlayer(app, title: "Night Ferry", status: "Playing")
        app.buttons["home.filter.songs"].tap()
        let playAll = app.buttons["Play all of To get you started"]
        XCTAssertTrue(playAll.waitForExistence(timeout: 5))
        playAll.tap()
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")
        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(app.buttons["nowPlaying.next"].waitForExistence(timeout: 5))
        app.buttons["nowPlaying.next"].tap()
        waitUntil { app.staticTexts["nowPlaying.title"].label == "Fixture Current" }
    }

    @MainActor
    func testPersonalHomeMixAndArtistDiscovery() throws {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        let mixes = app.buttons["home.filter.mixes"]
        XCTAssertFalse(app.buttons["home.search"].exists)
        let top = mixes.frame.minY
        let first = app.buttons["track.fixAAAAAAA1"].firstMatch
        revealAbovePlayer(first, in: app)
        captureDark(app, "personal-middle")
        let feature = app.buttons["mix.fixREPLAY01"]
        revealAbovePlayer(feature, in: app)
        XCTAssertTrue(app.buttons["track.more.fixREPLAY01"].exists)
        captureDark(app, "personal-card")
        app.buttons["home.feature.artist"].tap()
        XCTAssertTrue(app.navigationBars["Fixture Trio"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(feature.waitForExistence(timeout: 5))
        feature.tap()
        assertMiniPlayer(app, title: "Fixture Encore", status: "Playing")
        let album = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(album, in: app)
        XCTAssertTrue(app.buttons["Discover more from Fixture Band"].exists)
        XCTAssertEqual(mixes.frame.minY, top, accuracy: 1)
        captureDark(app, "personal-artists")
        let related = app.buttons["card.UCfixtureartist000000002"].firstMatch
        revealAbovePlayer(related, in: app)
        XCTAssertTrue(app.buttons["More like Fixture Band"].exists)
        revealAbovePlayer(app.buttons["home.shortcut.settings"], in: app)
        captureDark(app, "personal-bottom")
        for label in ["Charts", "Moods & genres", "New releases", "See all"] {
            XCTAssertFalse(app.staticTexts[label].exists, label)
        }
        XCTAssertFalse(app.buttons["card.PLfixtureplaylist01"].exists)
        XCTAssertFalse(app.buttons["track.fixWAVE0001"].exists)
        mixes.tap()
        XCTAssertTrue(app.buttons["mix.fixAAAAAAA1"].isHittable)
        XCTAssertFalse(app.buttons["home.recents.all"].exists)
        XCTAssertTrue(app.buttons["mix.fixREPLAY01"].isHittable)
    }

    @MainActor
    func testProviderOnlyHomeStartsAtSearchAndKeepsLibraryAccess() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures", "-ReefUITestNewListener"]
        app.launch()
        let find = app.buttons["home.empty.search"]
        XCTAssertTrue(find.waitForExistence(timeout: 10))
        for label in ["Charts", "Moods & genres", "New releases", "Recents", "Your top mixes"] {
            XCTAssertFalse(app.staticTexts[label].exists, label)
        }
        for id in ["home.tile.liked", "home.recents.all", "track.fixWAVE0001", "card.PLfixtureplaylist01",
                   "home.filter.songs", "home.filter.artists", "home.filter.mixes", "home.filter.moods"] {
            XCTAssertFalse(app.buttons[id].exists, id)
        }
        XCTAssertFalse(app.buttons["home.shortcut.shuffleLiked"].isEnabled)
        captureDark(app, "personal-cold")
        find.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["tab.search"].isSelected)
        app.buttons["search.cancel"].tap()
        let mood = app.buttons["search.browse.0"]
        XCTAssertTrue(mood.waitForExistence(timeout: 5))
        XCTAssertTrue(mood.label.contains("Chill"))
        mood.tap()
        XCTAssertTrue(app.navigationBars["Chill"].waitForExistence(timeout: 5))
        app.buttons["tab.library"].tap()
        XCTAssertTrue(app.buttons["library.kept"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testShortcutsOpenTheirPagesAndShuffleLikedPlaysTheLikedSongs() throws {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        let liked = app.buttons["home.tile.liked"]
        revealAbovePlayer(liked, in: app)
        liked.tap()
        XCTAssertTrue(app.navigationBars["Liked Songs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["track.fixLIKE0001"].firstMatch.waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        revealAbovePlayer(app.buttons["home.shortcut.kept"], in: app)
        app.buttons["home.shortcut.kept"].tap()
        XCTAssertTrue(app.navigationBars["Kept Songs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["track.fixKEPT0001"].firstMatch.waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        revealAbovePlayer(app.buttons["home.shortcut.settings"], in: app)
        app.buttons["home.shortcut.settings"].tap()
        XCTAssertTrue(app.textFields["server.address"].waitForExistence(timeout: 10))
        app.buttons["settings.done"].tap()

        let shuffle = app.buttons["home.shortcut.shuffleLiked"]
        waitUntil { shuffle.isEnabled }
        shuffle.tap()
        assertMiniPlayer(app, title: "Liked Fixture", status: "Playing")
        XCTAssertEqual(app.buttons["miniPlayer.like"].label, "Unlike", "it is one of the liked songs")
        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(app.buttons["nowPlaying.shuffle"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["nowPlaying.shuffle"].value as? String, "On")
        app.buttons["Done"].tap()
    }

    @MainActor
    func testLibraryChipsFilterAndLayoutShowTheRealLists() throws {
        let app = launch()
        app.buttons["tab.library"].tap()
        let liked = app.buttons["library.liked"]
        let playlist = app.buttons["playlist.a1b2c3d4"]
        let artist = app.buttons["library.artist.name:library artist"]
        XCTAssertTrue(liked.waitForExistence(timeout: 10))
        XCTAssertTrue(playlist.waitForExistence(timeout: 10))
        // Everything in one list: liked and kept songs, playlists, then the artists on them.
        XCTAssertTrue(liked.label.contains("1 song"), liked.label)
        XCTAssertTrue(app.buttons["library.kept"].label.contains("On Android"))
        XCTAssertLessThan(liked.frame.minY, playlist.frame.minY)
        XCTAssertTrue(artist.waitForExistence(timeout: 5))
        XCTAssertLessThan(playlist.frame.minY, artist.frame.minY)
        XCTAssertEqual(liked.frame.minX, artist.frame.minX, accuracy: 1)

        // The order on the left, list or grid on the right.
        let sort = app.buttons["library.sort"].firstMatch
        let layout = app.buttons["library.layout"]
        XCTAssertEqual(sort.value as? String, "Default Order")
        XCTAssertLessThan(sort.frame.midX, layout.frame.midX)
        XCTAssertEqual(layout.label, "Show as Grid")
        layout.tap()
        waitUntil { layout.label == "Show as List" }
        // Three to a row.
        waitUntil { liked.frame.width < app.windows.firstMatch.frame.width / 3 }
        XCTAssertEqual(liked.frame.minY, app.buttons["library.kept"].frame.minY, accuracy: 1)
        layout.tap()
        waitUntil { layout.label == "Show as Grid" }

        app.buttons["library.category.songs"].tap()
        let likedSong = app.buttons["track.fixLIKE0001"].firstMatch
        let keptSong = app.buttons["track.fixKEPT0001"].firstMatch
        XCTAssertTrue(likedSong.waitForExistence(timeout: 10))
        XCTAssertTrue(keptSong.exists)
        XCTAssertFalse(playlist.exists, "Songs shows songs only")
        XCTAssertTrue(app.buttons["library.category.songs"].isSelected)
        XCTAssertEqual(app.staticTexts["library.summary"].label, "2 songs")
        XCTAssertLessThan(likedSong.frame.minY, keptSong.frame.minY)

        app.buttons["library.searchToggle"].tap()
        let field = app.textFields["library.search"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("Kept")
        waitUntil { !likedSong.exists }
        XCTAssertTrue(keptSong.exists)
        XCTAssertEqual(app.staticTexts["library.summary"].label, "1 song")
        app.buttons["Clear"].tap()
        waitUntil { likedSong.exists }
        app.buttons["library.searchToggle"].tap()
        waitUntil { !field.exists }

        sort.tap()
        let byName = app.collectionViews.buttons["Name"].firstMatch
        XCTAssertTrue(byName.waitForExistence(timeout: 5))
        XCTAssertTrue(app.collectionViews.buttons["Default Order"].firstMatch.isSelected)
        byName.tap()
        waitUntil { sort.value as? String == "Name" }
        waitUntil { keptSong.frame.maxY <= likedSong.frame.minY }  // Kept before Liked

        app.buttons["library.category.artists"].tap()
        XCTAssertTrue(artist.waitForExistence(timeout: 5))
        artist.tap()
        XCTAssertTrue(app.navigationBars["Library Artist"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.buttons["library.category.playlists"].tap()
        XCTAssertTrue(playlist.waitForExistence(timeout: 5))
        XCTAssertFalse(liked.exists)
        // The cross shows everything again.
        app.buttons["library.category.all"].tap()
        XCTAssertTrue(liked.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["library.category.all"].exists)
    }

    @MainActor
    func testSettingsShowsTheServersFourSourcesAndNoServiceConnections() throws {
        let app = launch()
        app.buttons["settings.open"].firstMatch.tap()
        XCTAssertTrue(app.textFields["server.address"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["server.sources"].firstMatch.waitForExistence(timeout: 10))
        // No service connections: the screen ends with the server's status.
        for _ in 0..<3 {
            app.swipeUp()
        }
        let connections = NSPredicate(format: "identifier BEGINSWITH 'connection.' OR label == 'Services'")
        XCTAssertEqual(app.descendants(matching: .any).matching(connections).count, 0)
        app.buttons["settings.done"].tap()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
    }

    /// The full player, closed by its arrow or pulled down, leaves the same song and queue on every tab.
    @MainActor
    func testThePlayerOpensAndClosesBothWaysWithTheSameSongAndQueue() throws {
        let app = launch()
        app.buttons["tab.search"].tap()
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

        for tab in ["tab.library", "tab.search", "tab.home"] {
            app.buttons[tab].tap()
            assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")
        }
        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Fixture Tide")
        XCTAssertEqual(upcoming(app), queue)
        // Pulled down this time, like any sheet: from its header to low on the screen.
        app.staticTexts["nowPlaying.header"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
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
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        captureDark(app, "home-idle")
        app.buttons["tab.search"].tap()
        XCTAssertTrue(app.staticTexts["Browse all"].waitForExistence(timeout: 10))
        captureDark(app, "search-discovery")
        app.descendants(matching: .any)["search.field"].firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        captureDark(app, "search-focused")
        app.descendants(matching: .any)["search.field"].firstMatch.typeText("Tide\n")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        revealAbovePlayer(tide, in: app)
        tide.tap()
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing")
        captureDark(app, "search-playing")

        app.buttons["tab.home"].tap()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 5))
        captureDark(app, "home")
        // The grid precedes mixes and compact Recents. The next song shelf still peeks at a third cover.
        let liked = app.buttons["home.tile.liked"].frame
        let firstList = app.buttons["home.tile.playlist.a1b2c3d4"].frame
        XCTAssertEqual(liked.height, 48, accuracy: 1)
        XCTAssertEqual(liked.minX, 16, accuracy: 1)
        XCTAssertEqual(firstList.minY, liked.minY, accuracy: 1)
        XCTAssertEqual(firstList.minX - liked.maxX, 8, accuracy: 1)
        XCTAssertLessThan(liked.maxY, app.staticTexts["Your top mixes"].frame.minY)
        XCTAssertLessThan(app.buttons["mix.fixAAAAAAA1"].frame.maxY, app.staticTexts["Recents"].frame.minY)
        XCTAssertEqual(app.buttons["recent.fixHEARD001"].frame.width, 86, accuracy: 1)
        revealAbovePlayer(app.buttons["track.fixAAAAAAA1"].firstMatch, in: app)
        captureDark(app, "home-songs")
        let window = app.windows.firstMatch.frame
        let filters = app.buttons["home.filter.all"].frame
        let cards = try ["fixAAAAAAA1", "fixAAAAAAA2", "fixAAAAAAA3"].map { id in
            try XCTUnwrap(app.buttons.matching(identifier: "track.\(id)").allElementsBoundByIndex.first { $0.exists }, id).frame
        }
        XCTAssertGreaterThanOrEqual(cards[0].minY, filters.maxY)
        XCTAssertLessThan(cards[0].minY - app.staticTexts["To get you started"].frame.maxY, 20)
        XCTAssertEqual(cards[0].width, 150, accuracy: 1)
        XCTAssertEqual(cards[1].minX - cards[0].maxX, 16, accuracy: 1)
        XCTAssertLessThanOrEqual(cards[1].maxX, window.maxX)
        XCTAssertTrue(cards[2].minX < window.maxX && cards[2].maxX > window.maxX, "the third peeks in: \(cards[2])")
        revealAbovePlayer(app.buttons["mix.fixREPLAY01"], in: app)
        captureDark(app, "home-feature")
        // The album shelf draws its cards (it once laid out empty inside a nested lazy stack).
        let newRelease = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(newRelease, in: app)
        XCTAssertGreaterThan(newRelease.frame.height, 100)
        captureDark(app, "home-shelves")
        newRelease.tap()
        XCTAssertTrue(app.staticTexts["page.title"].waitForExistence(timeout: 10))
        captureDark(app, "album", tinted: true)
        assertAbovePlayer(app, ["page.play", "page.shuffle", "track.fixALBUM001"])
        app.swipeUp()
        captureDark(app, "album-scrolled", tinted: true)
        app.swipeDown()
        // Its credit opens the artist: the portrait from the top of the screen, popular songs, then the releases.
        app.buttons["Fixture Band"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Popular"].waitForExistence(timeout: 10))
        captureDark(app, "artist", tinted: true)
        assertAbovePlayer(app, ["page.play", "page.shuffle", "track.fixAAAAAAA1"])
        let allSongs = app.buttons["artist.allSongs"]
        revealAbovePlayer(allSongs, in: app)
        captureDark(app, "artist-songs", tinted: true)
        // Scrolled past its portrait, the bar names the page and the releases show.
        for _ in 0..<3 { app.swipeUp() }
        captureDark(app, "artist-releases", tinted: true)
        XCTAssertTrue(app.staticTexts["Albums"].exists)
        for _ in 0..<3 { app.swipeDown() }
        revealAbovePlayer(allSongs, in: app)
        allSongs.tap()
        XCTAssertTrue(app.navigationBars["Fixture Waves"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["track.fixWAVE0001"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "playlist-remote", tinted: true)
        assertAbovePlayer(app, ["page.play", "page.shuffle", "page.download", "track.fixWAVE0001", "track.fixWAVE0002"])
        for _ in 0..<3 { app.navigationBars.buttons.element(boundBy: 0).tap() }

        app.buttons["tab.library"].tap()
        XCTAssertTrue(app.buttons["playlist.a1b2c3d4"].waitForExistence(timeout: 10))
        captureDark(app, "library")
        app.buttons["library.layout"].tap()
        captureDark(app, "library-grid")
        app.buttons["library.category.songs"].tap()
        XCTAssertTrue(app.buttons["track.fixLIKE0001"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "library-songs")
        app.buttons["library.layout"].tap()
        app.buttons["library.category.all"].tap()
        app.buttons["library.sort"].firstMatch.tap()
        XCTAssertTrue(app.collectionViews.buttons["Name"].firstMatch.waitForExistence(timeout: 5))
        captureDark(app, "library-sort")
        app.collectionViews.buttons["Default Order"].firstMatch.tap()
        app.buttons["playlist.a1b2c3d4"].tap()
        XCTAssertTrue(app.navigationBars["Road Trip"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["track.fixKEPT0001"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "playlist-saved", tinted: true)
        assertAbovePlayer(app, ["page.play", "page.shuffle", "page.download", "playlist.edit", "playlist.options",
                                "track.fixAAAAAAA1", "track.fixAAAAAAA2", "track.fixKEPT0001"])
        app.buttons["playlist.edit"].tap()
        captureDark(app, "playlist-editing", tinted: true)
        app.buttons["playlist.edit"].tap()
        app.buttons["track.more.fixAAAAAAA2"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Add to Playlist…"].waitForExistence(timeout: 5))
        captureDark(app, "song-menu", tinted: true)
        app.buttons["Add to Playlist…"].tap()
        XCTAssertTrue(app.buttons["addTo.new"].waitForExistence(timeout: 5))
        captureDark(app, "add-to-playlist")
        app.buttons["Cancel"].firstMatch.tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["library.kept"].tap()
        XCTAssertTrue(app.buttons["track.fixKEPT0001"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "library-kept", tinted: true)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["tab.create"].tap()
        XCTAssertTrue(app.textFields["playlist.nameField"].waitForExistence(timeout: 5))
        captureDark(app, "create")
        app.buttons["playlist.create.cancel"].tap()

        app.buttons["settings.open"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["server.sources"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "settings")
        app.buttons["settings.done"].tap()

        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForExistence(timeout: 5))
        captureDark(app, "nowPlaying", tinted: true)
        assertPlayerFits(app)
        app.swipeUp()
        captureDark(app, "nowPlaying-lyrics", tinted: true)
        app.swipeDown()
        app.buttons["nowPlaying.queue"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["queue.current"].firstMatch.waitForExistence(timeout: 5))
        captureDark(app, "queue", tinted: true)
        app.buttons["queue.edit"].tap()
        captureDark(app, "queue-editing", tinted: true)
        app.buttons["queue.edit"].tap()
        app.buttons["queue.close"].tap()
        app.buttons["nowPlaying.lyrics"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["First fixture line"].firstMatch.waitForExistence(timeout: 10))
        captureDark(app, "lyrics", tinted: true)
        app.buttons["lyrics.close"].tap()
        // A title that wraps takes its room from the cover, not from the controls.
        for title in ["Fixture Current", "Fixture Undertow"] {
            app.buttons["nowPlaying.next"].tap()
            waitUntil { app.staticTexts["nowPlaying.title"].label.hasPrefix(title) }
        }
        captureDark(app, "nowPlaying-long", tinted: true)
        assertPlayerFits(app)
        app.buttons["nowPlaying.queue"].tap()
        XCTAssertTrue(app.buttons["queue.history.1"].waitForExistence(timeout: 5))
        captureDark(app, "queue-played", tinted: true)
        app.buttons["queue.history.0"].tap()
        app.buttons["queue.close"].tap()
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

    /// The player's timeline, transport, save controls, Lyrics and Queue are on its first screen, its cover large.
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
        app.buttons["queue.close"].tap()
        XCTAssertTrue(app.buttons["nowPlaying.queue"].waitForExistence(timeout: 5))
        return rows
    }

    /// Attaches the screen, after checking its page is dark: its leading margin, down the screen, is near black.
    @MainActor
    private func captureDark(_ app: XCUIApplication, _ name: String, tinted: Bool = false,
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
            // A page in its cover's colour is lighter than charcoal, but still dark.
            XCTAssertLessThan(brightness(image, at: point), tinted ? 125 : 70, "\(name) isn't dark at \(point.origin)",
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
            // In the page's leading margin: at the trailing edge a long page's scroll bar takes the drag and scrubs.
            let x = area.minX + 24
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
        for id in ["search.field", "search.source", "search.filters", "home.filter.all", "library.category.songs"] {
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
            if titleText.label == title, statusText.value as? String == status { return }
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTFail("mini player shows \(titleText.label) / \(statusText.value ?? "")", file: file, line: line)
    }
}
