import XCTest

/// Fixture UI tests: a throwaway server inside the app and a silent media engine (`-ReefUITestFixtures`), so they
/// never touch the real server or library. Each launch starts from the fixture's initial state.
final class PlaybackSmokeUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Home → detail → play, with the one player surviving every route

    @MainActor
    func testHomeAlbumPlaysAndTheMiniPlayerSurvivesEveryRoute() throws {
        let app = launchWithFixtures()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))

        let album = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(album, in: app)
        album.tap()
        XCTAssertTrue(app.staticTexts["page.title"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["page.title"].label, "Fixture Deep")
        let deepTwo = app.buttons["track.fixALBUM002"].firstMatch
        revealAbovePlayer(deepTwo, in: app)
        deepTwo.tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Playing", playPause: "Pause")

        // The album's artist, and from there back.
        let artistLink = app.buttons["Fixture Band"].firstMatch
        scrollTo(artistLink, in: app)
        artistLink.tap()
        XCTAssertTrue(app.staticTexts["Popular"].waitForExistence(timeout: 10))
        assertMiniPlayer(app, title: "Deep Two", status: "Playing", playPause: "Pause")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Tabs, Settings and Now Playing never touch the player.
        app.buttons["tab.search"].tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Playing", playPause: "Pause")
        app.buttons["tab.library"].tap()
        XCTAssertTrue(app.buttons["library.kept"].waitForExistence(timeout: 10))
        assertMiniPlayer(app, title: "Deep Two", status: "Playing", playPause: "Pause")
        app.buttons["settings.open"].firstMatch.tap()
        XCTAssertTrue(app.textFields["server.address"].waitForExistence(timeout: 10))
        app.buttons["settings.done"].tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Playing", playPause: "Pause")

        app.buttons["miniPlayer.playPause"].tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Paused", playPause: "Play")
        app.buttons["tab.home"].tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Paused", playPause: "Play")
        app.buttons["miniPlayer.playPause"].tap()
        app.staticTexts["miniPlayer.title"].tap()
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["nowPlaying.title"].label, "Deep Two")
        app.buttons["Done"].tap()
        assertMiniPlayer(app, title: "Deep Two", status: "Playing", playPause: "Pause")

        // A Home song card replaces the queue.
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        scrollTo(tide, in: app, up: false)
        // A visible sliver can pass isHittable while the center tap lands on a pinned bar.
        revealAbovePlayer(tide, in: app)
        tide.tap()
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing", playPause: "Pause")
    }

    // MARK: - Search: sources, states, keep

    @MainActor
    func testSearchSourcesAndKeep() throws {
        let app = launchWithFixtures()
        app.buttons["tab.search"].tap()
        search(app, "fixture")

        // YouTube (the server's default) shows grouped results.
        XCTAssertTrue(app.buttons["card.UCfixtureartist000000001"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["track.fixAAAAAAA1"].firstMatch.tap()
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing", playPause: "Pause")

        // Download it to Android (a keep on the server) and follow the keep in Library.
        app.buttons["track.more.fixAAAAAAA2"].firstMatch.tap()
        app.buttons["Download to Android"].tap()

        // Another source.
        app.buttons["search.source"].firstMatch.tap()
        app.collectionViews.buttons["SoundCloud"].firstMatch.tap()
        let soundCloud = app.buttons["track.sc:fixSC001"].firstMatch
        XCTAssertTrue(soundCloud.waitForExistence(timeout: 10))
        soundCloud.tap()
        assertMiniPlayer(app, title: "Fixture SoundCloud Song", status: "Playing", playPause: "Pause")

        app.buttons["tab.library"].tap()
        let keep = app.descendants(matching: .any)["keep.fixAAAAAAA2"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 10))
        let saved = NSPredicate(format: "label CONTAINS 'Saved on Android'")
        expectation(for: saved, evaluatedWith: keep)
        waitForExpectations(timeout: 15)
        app.buttons["library.kept"].tap()
        XCTAssertTrue(app.buttons["track.fixAAAAAAA2"].firstMatch.waitForExistence(timeout: 10))
        assertMiniPlayer(app, title: "Fixture SoundCloud Song", status: "Playing", playPause: "Pause")
    }

    @MainActor
    func testSearchLoadingErrorAndRetry() throws {
        let app = launchWithFixtures()
        app.buttons["tab.search"].tap()
        search(app, "slow")
        XCTAssertTrue(app.staticTexts["Searching"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))

        search(app, "flaky", replacing: true)
        XCTAssertTrue(app.staticTexts["Search Failed"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["The connection dropped Try again."].exists)
        app.buttons["state.retry"].tap()
        XCTAssertTrue(app.buttons["track.fixAAAAAAA1"].firstMatch.waitForExistence(timeout: 10))
    }

    // MARK: - Library playlists

    @MainActor
    func testPlaylistCreateRenameAddReorderRemoveDelete() throws {
        let app = launchWithFixtures()
        app.buttons["tab.library"].tap()
        XCTAssertTrue(app.buttons["playlist.a1b2c3d4"].waitForExistence(timeout: 10))

        // Create: the new playlist opens, empty.
        app.buttons["library.newPlaylist"].tap()
        let name = app.textFields["playlist.nameField"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.typeText("Gym")
        app.buttons["playlist.create"].tap()
        XCTAssertTrue(app.staticTexts["No songs yet. Add some from any song's menu."].waitForExistence(timeout: 10))

        // Add two songs from Search.
        app.buttons["tab.search"].tap()
        search(app, "fixture")
        for id in ["fixAAAAAAA1", "fixAAAAAAA2"] {
            let more = app.buttons["track.more.\(id)"].firstMatch
            XCTAssertTrue(more.waitForExistence(timeout: 10))
            more.tap()
            app.buttons["Add to Playlist…"].tap()
            let target = app.buttons["addTo.f1000001"]
            XCTAssertTrue(target.waitForExistence(timeout: 10))
            target.tap()
            XCTAssertTrue(target.waitForNonExistence(timeout: 10))
        }

        // Back in Library, the playlist page shows them in order.
        app.buttons["tab.library"].tap()
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        let current = app.buttons["track.fixAAAAAAA2"].firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        XCTAssertLessThan(tide.frame.minY, current.frame.minY)

        // Rename.
        app.buttons["playlist.options"].tap()
        app.buttons["Rename…"].tap()
        let field = app.alerts.firstMatch.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.clearAndType("Gym Mix")
        app.alerts.buttons["Rename"].tap()
        XCTAssertTrue(app.staticTexts["Gym Mix"].firstMatch.waitForExistence(timeout: 10))

        // Reorder from the row's menu: Tide moves below Current.
        app.buttons["track.more.fixAAAAAAA1"].firstMatch.tap()
        app.buttons["Move Down"].tap()
        waitUntil { tide.frame.minY > current.frame.minY }

        // Reorder with Edit: drag Tide back above Current.
        app.buttons["playlist.edit"].tap()
        let handles = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reorder'"))
        waitUntil { handles.count == 2 }
        let top = handles.element(boundBy: 0), moved = handles.element(boundBy: 1)
        // Both handles wholly on screen: below the bar and clear of the strip (nothing plays, so no player over it).
        let strip = app.buttons["tab.home"]
        let bar = app.navigationBars.firstMatch
        for _ in 0..<4 where moved.frame.maxY > strip.frame.minY - 16 {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertLessThan(moved.frame.maxY, strip.frame.minY - 16, "the dragged handle is under the strip")
        XCTAssertGreaterThan(top.frame.minY, bar.frame.maxY, "the target handle is under the navigation bar")
        XCTAssertTrue(top.isHittable && moved.isHittable)
        XCTAssertLessThan(top.frame.minY, moved.frame.minY)
        moved.press(forDuration: 0.8, thenDragTo: top, withVelocity: .slow, thenHoldForDuration: 0.5)
        waitUntil { tide.frame.minY < current.frame.minY }
        app.buttons["playlist.edit"].tap()
        waitUntil { tide.frame.minY < current.frame.minY }

        // Remove Current from its menu.
        app.buttons["track.more.fixAAAAAAA2"].firstMatch.tap()
        app.buttons["Remove from Playlist"].tap()
        XCTAssertTrue(current.waitForNonExistence(timeout: 10))
        XCTAssertTrue(tide.exists)

        // Delete, after confirming.
        app.buttons["playlist.options"].tap()
        app.buttons["Delete Playlist…"].tap()
        let confirm = app.buttons["Delete Playlist"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.buttons["playlist.a1b2c3d4"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["playlist.f1000001"].exists)
    }

    @MainActor
    func testSettingsChecksTheFixtureServer() throws {
        // An older server also lists its library and the retired providers: Settings names the same four.
        for arguments in [[], ["-ReefUITestAllSources"]] {
            let app = launchWithFixtures(arguments)
            app.buttons["settings.open"].firstMatch.tap()
            let address = app.textFields["server.address"]
            XCTAssertTrue(address.waitForExistence(timeout: 10))
            XCTAssertEqual(address.value as? String, "http://100.78.71.110:5274")
            let sources = app.descendants(matching: .any)["server.sources"]
            XCTAssertTrue(sources.waitForExistence(timeout: 10), app.debugDescription)
            // In words: the server's own "ok" and its source keys never show.
            let text = sources.label + " " + String(describing: sources.value ?? "")
            XCTAssertTrue(text.contains("YouTube, SoundCloud, Spotify, Apple Music"), text)
            XCTAssertFalse(text.contains("yt"), text)
            XCTAssertFalse(text.contains("Library") || text.contains("Monochrome") || text.contains("other source"), text)
            let status = app.descendants(matching: .any)["server.status"].firstMatch
            let health = status.label + " " + String(describing: status.value ?? "")
            XCTAssertTrue(health.contains("Reef server"), health)
            XCTAssertTrue(health.contains("Connected"), health)
        }
    }

    // MARK: - Player: queue, modes, lyrics, placeholders, restoring

    @MainActor
    func testQueueEditingAndModesKeepTheOnePlayer() throws {
        let app = launchWithFixtures()
        app.buttons["tab.search"].tap()
        search(app, "fixture")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        tide.tap()
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing", playPause: "Pause")

        // Queue: Tide, Current, Undertow. Play Next Undertow, Add Current to the end.
        // The pinned search field and the mini player leave less of the list in view: bring each menu into it.
        let undertowMore = app.buttons["track.more.fixAAAAAAA3"].firstMatch
        revealAbovePlayer(undertowMore, in: app)
        undertowMore.tap()
        app.buttons["Play Next"].tap()
        let currentMore = app.buttons["track.more.fixAAAAAAA2"].firstMatch
        revealAbovePlayer(currentMore, in: app)
        currentMore.tap()
        app.buttons["Add to Queue"].tap()
        assertMiniPlayer(app, title: "Fixture Tide", status: "Playing", playPause: "Pause")

        app.staticTexts["miniPlayer.title"].tap()
        app.buttons["nowPlaying.queue"].tap()
        let current = app.descendants(matching: .any)["queue.current"].firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertTrue(current.label.contains("Fixture Tide"), current.label)
        let first = app.buttons["queue.upcoming.0"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains("Fixture Undertow"), first.label)
        XCTAssertTrue(app.buttons["queue.upcoming.3"].exists)
        XCTAssertFalse(app.buttons["queue.upcoming.4"].exists)

        // Swipe the first upcoming row away: the same song queued again later stays.
        first.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        waitUntil { app.buttons["queue.upcoming.0"].label.contains("Fixture Current") }
        XCTAssertFalse(app.buttons["queue.upcoming.3"].exists)
        XCTAssertTrue(app.buttons["queue.upcoming.1"].label.contains("Fixture Undertow"))

        // Drag Undertow above the first Current with Edit's reorder handle: the current row and playback stay.
        app.buttons["queue.edit"].tap()
        let handles = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reorder'"))
        waitUntil { handles.count == 3 }
        handles.element(boundBy: 1).press(forDuration: 0.8, thenDragTo: handles.element(boundBy: 0),
                                           withVelocity: .slow, thenHoldForDuration: 0.5)
        app.buttons["queue.edit"].tap()
        waitUntil { app.buttons["queue.upcoming.0"].label.contains("Fixture Undertow") }
        XCTAssertTrue(app.buttons["queue.upcoming.1"].label.contains("Fixture Current"))
        XCTAssertTrue(app.buttons["queue.upcoming.2"].label.contains("Fixture Current"))
        XCTAssertFalse(app.buttons["queue.upcoming.3"].exists)
        XCTAssertTrue(current.label.contains("Fixture Tide"), current.label)
        app.buttons["queue.close"].tap()
        let title = app.staticTexts["nowPlaying.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Fixture Tide")
        XCTAssertEqual(app.staticTexts["nowPlaying.status"].value as? String, "Playing")
        XCTAssertEqual(app.buttons["nowPlaying.playPause"].label, "Pause")
        app.buttons["nowPlaying.queue"].tap()

        // Tapping a row plays that occurrence.
        XCTAssertTrue(app.buttons["queue.upcoming.0"].waitForExistence(timeout: 5))
        app.buttons["queue.upcoming.0"].tap()
        waitUntil { current.label.contains("Fixture Undertow") }

        // Modes: the queue's own tiles and the player's buttons are the same ones.
        app.buttons["queue.repeat"].tap()
        waitUntil { app.buttons["queue.repeat"].value as? String == "All" }
        app.buttons["queue.close"].tap()
        XCTAssertTrue(app.buttons["nowPlaying.repeat"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["nowPlaying.repeat"].value as? String, "All")
        let shuffle = app.buttons["nowPlaying.shuffle"]
        XCTAssertTrue(shuffle.waitForExistence(timeout: 5))
        XCTAssertEqual(shuffle.value as? String, "Off")
        shuffle.tap()
        waitUntil { shuffle.value as? String == "On" }
        let repeatButton = app.buttons["nowPlaying.repeat"]
        for value in ["One", "Off", "All", "One", "Off"] {
            repeatButton.tap()
            waitUntil { repeatButton.value as? String == value }
        }
        app.buttons["Done"].tap()
        assertMiniPlayer(app, title: "Fixture Undertow (An Extremely Long Extended Version Title That Has To Wrap On Small Phones)",
                         status: "Playing", playPause: "Pause")
    }

    @MainActor
    func testLyricsSyncedPlainAndMissing() throws {
        let app = launchWithFixtures()
        app.buttons["tab.search"].tap()
        search(app, "fixture")
        let tide = app.buttons["track.fixAAAAAAA1"].firstMatch
        XCTAssertTrue(tide.waitForExistence(timeout: 10))
        tide.tap()
        app.staticTexts["miniPlayer.title"].tap()

        app.buttons["nowPlaying.lyrics"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["First fixture line"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["Third fixture line"].firstMatch.exists)
        app.buttons["lyrics.close"].tap()

        app.buttons["nowPlaying.next"].tap()
        XCTAssertTrue(app.staticTexts["nowPlaying.title"].waitForExistence(timeout: 5))
        waitUntil { app.staticTexts["nowPlaying.title"].label == "Fixture Current" }
        app.buttons["nowPlaying.lyrics"].tap()
        XCTAssertTrue(app.staticTexts["lyrics.plain"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["lyrics.plain"].label.contains("Plain fixture words"))
        app.buttons["lyrics.close"].tap()

        app.buttons["nowPlaying.next"].tap()
        waitUntil { app.staticTexts["nowPlaying.title"].label.hasPrefix("Fixture Undertow") }
        app.buttons["nowPlaying.lyrics"].tap()
        XCTAssertTrue(app.staticTexts["No Lyrics"].waitForExistence(timeout: 10))
        // The timeline and Play stay at the foot of the lyrics.
        XCTAssertTrue(app.sliders["Position"].exists)
        app.buttons["lyrics.playPause"].tap()
        waitUntil { app.buttons["lyrics.playPause"].label == "Play" }
        app.buttons["lyrics.playPause"].tap()
        waitUntil { app.buttons["lyrics.playPause"].label == "Pause" }
        app.buttons["lyrics.close"].tap()
        app.buttons["Done"].tap()
        assertMiniPlayer(app, title: "Fixture Undertow (An Extremely Long Extended Version Title That Has To Wrap On Small Phones)",
                         status: "Playing", playPause: "Pause")
    }

    /// Dragging the lyrics stops them following the song until Follow Lyrics, which never moves the playback.
    @MainActor
    func testDraggingTheLyricsDetachesThemUntilFollowLyrics() throws {
        let app = launchWithFixtures()
        XCTAssertTrue(app.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        let album = app.buttons["card.MPREfixturealbum01"].firstMatch
        revealAbovePlayer(album, in: app)
        album.tap()
        let deepThree = app.buttons["track.fixALBUM003"].firstMatch
        XCTAssertTrue(deepThree.waitForExistence(timeout: 10))
        revealAbovePlayer(deepThree, in: app)
        deepThree.tap()
        app.staticTexts["miniPlayer.title"].tap()
        app.buttons["nowPlaying.lyrics"].tap()
        func line(_ number: Int) -> XCUIElement { app.buttons["Deep line \(number)"].firstMatch }
        XCTAssertTrue(line(4).waitForExistence(timeout: 10))
        let follow = app.buttons["lyrics.follow"]
        let window = app.windows.firstMatch.frame

        // A tap seeks, and the lyrics go with it: that isn't scrolling away.
        line(8).tap()
        waitUntil { line(8).isSelected && abs(line(8).frame.midY - window.midY) < 120 }
        XCTAssertFalse(follow.exists)

        // A drag is: the line being sung leaves the screen and stays away.
        for _ in 0..<2 { app.swipeUp() }
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        XCTAssertFalse(line(8).exists && line(8).isHittable)
        attach("lyrics-detached")

        // Follow Lyrics brings it back, still the line being sung.
        follow.tap()
        waitUntil { line(8).exists && line(8).isHittable && abs(line(8).frame.midY - window.midY) < 120 }
        XCTAssertTrue(line(8).isSelected, "the song didn't move")
        waitUntil { !follow.exists }
        attach("lyrics-following")

        // And they follow again.
        line(11).tap()
        waitUntil { line(11).isSelected && abs(line(11).frame.midY - window.midY) < 120 }

        // Another song's lyrics start out following, even if the last one's were left behind.
        app.swipeUp()
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        app.buttons["lyrics.close"].tap()
        // This far into a song Previous first starts it over; pressed again it goes back one.
        app.buttons["Previous"].firstMatch.tap()
        waitUntil { app.staticTexts["0:00"].exists }
        XCTAssertEqual(app.staticTexts["nowPlaying.title"].label, "Deep Three")
        app.buttons["Previous"].firstMatch.tap()
        waitUntil { app.staticTexts["nowPlaying.title"].label == "Deep Two" }
        app.buttons["nowPlaying.next"].tap()
        waitUntil { app.staticTexts["nowPlaying.title"].label == "Deep Three" }
        app.buttons["nowPlaying.lyrics"].tap()
        XCTAssertTrue(line(2).waitForExistence(timeout: 10))
        XCTAssertFalse(follow.exists)
    }

    @MainActor
    func testImportedPlaceholdersAreMatchedBeforePlayingOrSayWhyNot() throws {
        let app = launchWithFixtures()
        app.buttons["tab.library"].tap()
        let playlist = app.buttons["playlist.b2c3d4e5"]
        XCTAssertTrue(playlist.waitForExistence(timeout: 10))
        playlist.tap()
        let placeholder = app.buttons["track.pq:0123abcd"].firstMatch
        XCTAssertTrue(placeholder.waitForExistence(timeout: 10))
        placeholder.tap()
        assertMiniPlayer(app, title: "Fixture Import Match", status: "Playing", playPause: "Pause")

        let missing = app.buttons["track.pq:fedcba98"].firstMatch
        revealAbovePlayer(missing, in: app)
        missing.tap()
        assertMiniPlayer(app, title: "Fixture Missing", status: "Couldn't play", playPause: "Play")
        app.staticTexts["miniPlayer.title"].tap()
        let message = app.staticTexts["nowPlaying.message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertTrue(message.label.contains("wasn't found"), message.label)
        app.buttons["Done"].tap()
    }

    @MainActor
    func testTheQueueComesBackPausedAfterARelaunch() throws {
        let app = launchWithFixtures()
        app.buttons["tab.search"].tap()
        search(app, "fixture")
        let current = app.buttons["track.fixAAAAAAA2"].firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        current.tap()
        assertMiniPlayer(app, title: "Fixture Current", status: "Playing", playPause: "Pause")
        app.terminate()

        let again = XCUIApplication()
        again.launchArguments = ["-ReefUITestFixtures", "-ReefUITestKeepSession"]
        again.launch()
        assertMiniPlayer(again, title: "Fixture Current", status: "Paused", playPause: "Play")
        again.buttons["miniPlayer.playPause"].tap()
        assertMiniPlayer(again, title: "Fixture Current", status: "Playing", playPause: "Pause")

        // A plain fixture launch starts empty: sessions never leak between test launches.
        again.terminate()
        let fresh = launchWithFixtures()
        XCTAssertTrue(fresh.staticTexts["Your top mixes"].waitForExistence(timeout: 10))
        XCTAssertFalse(fresh.staticTexts["miniPlayer.title"].exists, "nothing is queued, so no player")
        XCTAssertFalse(fresh.buttons["miniPlayer.playPause"].exists)
    }

    // MARK: - Helpers

    @MainActor
    private func launchWithFixtures(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures"] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func search(_ app: XCUIApplication, _ text: String, replacing: Bool = false) {
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if replacing {
            field.clearAndType(text + "\n")
        } else {
            field.typeText(text + "\n")
        }
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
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

    /// The part of the screen a tap can reach: under the navigation bar (and Search's pinned field), above the mini
    /// player.
    @MainActor
    private func visibleArea(_ app: XCUIApplication) -> CGRect {
        let window = app.windows.firstMatch.frame
        let bar = app.navigationBars.firstMatch
        let field = app.descendants(matching: .any)["search.field"].firstMatch
        var top = bar.exists ? bar.frame.maxY : window.minY + 60
        for pinned in [field, app.descendants(matching: .any)["search.source"].firstMatch,
                       app.descendants(matching: .any)["search.filters"].firstMatch,
                       app.buttons["home.filter.all"], app.buttons["library.category.songs"]]
        where pinned.exists && pinned.isHittable {
            top = max(top, pinned.frame.maxY + 8)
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

    /// Polls the mini player for up to five seconds.
    @MainActor
    private func assertMiniPlayer(_ app: XCUIApplication, title: String, status: String, playPause: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let titleText = app.staticTexts["miniPlayer.title"]
        let statusText = app.staticTexts["miniPlayer.status"]
        let button = app.buttons["miniPlayer.playPause"]
        XCTAssertTrue(titleText.waitForExistence(timeout: 5), file: file, line: line)
        let deadline = Date.now.addingTimeInterval(5)
        while Date.now < deadline {
            if titleText.label == title, statusText.value as? String == status, button.label == playPause {
                return
            }
            RunLoop.current.run(until: .now.addingTimeInterval(0.2))
        }
        XCTFail("mini player shows \(titleText.label) / \(statusText.value ?? "") / \(button.label)", file: file, line: line)
    }
}

private extension XCUIElement {
    func clearAndType(_ text: String) {
        tap()
        if let current = value as? String, !current.isEmpty {
            typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        typeText(text)
    }
}
