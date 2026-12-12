import XCTest

/// Settings › Services in the fixture app (`-ReefUITestFixtures`): the four services of a direct (`reef-direct-v1`)
/// fixture server, TIDAL's Connect through the fake official sign-in page (`-ReefUITestWebAuth`, never a browser or
/// the network) to a linked account whose playback stays unverified, Cancel, TIDAL's error callback, Disconnect, the
/// other three's setup with no Connect, and the pasted-link fallback refusing wrong and legacy links. Screenshots
/// are in light.
final class ConnectionSettingsUITests: XCTestCase {
    /// The fixture server's first pending OAuth state (`FixtureServer.oauthState(1)`).
    private static let firstState = "fixtureState1001" + String(repeating: "A", count: 27)
    private static let otherState = "fixtureState9999" + String(repeating: "A", count: 27)

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testConnectCompletesThroughTheOfficialSignIn() throws {
        let app = launch(webAuth: "complete")
        openServices(app)
        for key in ["am", "dz", "qb", "td"] {
            scrollTo(status(app, key), in: app)  // a Form row below the screen isn't in the hierarchy until scrolled to
            if key != "td" {
                XCTAssertTrue(status(app, key).label.contains("Setup needed"), key)
                XCTAssertFalse(app.buttons["connection.\(key).connect"].exists, "\(key) never offers Connect")
            }
        }
        XCTAssertTrue(status(app, "td").label.contains("Not linked"))
        attach(app, "services-light")

        tap(app.buttons["connection.td.connect"], in: app)
        waitUntil { self.status(app, "td").label.contains("Account linked") }
        let detail = app.staticTexts["connection.td.detail"]
        scrollTo(detail, in: app)
        XCTAssertTrue(detail.label.contains("Playback unverified"))
        XCTAssertTrue(app.buttons["connection.td.disconnect"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["connections.manual.field"].exists)
        assertNoBrowser(app)
        attach(app, "connected-light")
    }

    @MainActor
    func testCancelWhileWaitingForTheSignIn() throws {
        let app = launch(webAuth: "hold")
        openServices(app)
        tap(app.buttons["connection.td.connect"], in: app)
        let cancel = app.buttons["connection.td.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Waiting for TIDAL sign-in…"].exists)
        attach(app, "verifying-light")
        cancel.tap()
        waitUntil { self.status(app, "td").label.contains("Not linked") }
        XCTAssertFalse(app.descendants(matching: .any)["connections.manual.field"].exists)
        XCTAssertTrue(app.buttons["connection.td.connect"].isEnabled)
        assertNoBrowser(app)
        attach(app, "cancelled-light")
    }

    @MainActor
    func testADeclinedSignInIsCancelledAndSaysSo() throws {
        let app = launch(webAuth: "deny")
        openServices(app)
        tap(app.buttons["connection.td.connect"], in: app)
        let message = app.staticTexts["connection.td.message"]
        XCTAssertTrue(message.waitForExistence(timeout: 8))
        XCTAssertEqual(message.label, "TIDAL sign-in was declined. Choose Connect to try again.")
        waitUntil { self.status(app, "td").label.contains("Not linked") }
        XCTAssertTrue(app.buttons["connection.td.connect"].exists)
        assertNoBrowser(app)
        attach(app, "declined-light")
    }

    @MainActor
    func testAPastedLinkIsCheckedBeforeItIsUsed() throws {
        let app = launch(webAuth: "hold")
        openServices(app)
        tap(app.buttons["connection.td.connect"], in: app)
        let field = app.descendants(matching: .any)["connections.manual.field"].firstMatch
        scrollTo(field, in: app)  // a Form row below the screen isn't in the hierarchy until scrolled to
        let message = app.staticTexts["connections.manual.message"]

        paste("https://example.com/not-a-callback", into: field, app: app)
        scrollTo(message, in: app)
        XCTAssertEqual(message.label, "That isn't a TIDAL sign-in link for Reef.")
        XCTAssertNotEqual(field.value as? String, "https://example.com/not-a-callback")  // cleared, not echoed
        attach(app, "manual-invalid-light")

        // The retired gateway's link, even with this sign-in's state, is never used.
        paste("reef://session-grant?cb_version=v2grant&state=\(Self.firstState)&grant=g1", into: field, app: app)
        XCTAssertEqual(message.label, "That isn't a TIDAL sign-in link for Reef.")
        paste("reef://provider-oauth/td?state=\(Self.otherState)&code=c1", into: field, app: app)
        waitUntil { message.label == "That link belongs to another sign-in." }
        XCTAssertTrue(status(app, "td").label.contains("Sign-in started"))

        paste("reef://provider-oauth/td?state=\(Self.firstState)&code=c1", into: field, app: app)
        waitUntil { self.status(app, "td").label.contains("Account linked") }
        XCTAssertFalse(field.exists)
        assertNoBrowser(app)
    }

    @MainActor
    func testDisconnect() throws {
        let app = launch(webAuth: "complete")
        openServices(app)
        tap(app.buttons["connection.td.connect"], in: app)
        waitUntil { self.status(app, "td").label.contains("Account linked") }
        tap(app.buttons["connection.td.disconnect"], in: app)
        waitUntil { self.status(app, "td").label.contains("Not linked") }
        XCTAssertTrue(app.buttons["connection.td.connect"].exists)
    }

    // MARK: - Helpers

    @MainActor
    private func launch(webAuth: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ReefUITestFixtures", "-ReefUITestWebAuth", webAuth]
        app.launch()
        return app
    }

    @MainActor
    private func openServices(_ app: XCUIApplication) {
        let open = app.buttons["settings.open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        let qobuz = status(app, "qb")
        for _ in 0..<12 where !qobuz.exists {
            app.swipeUp()
        }
        XCTAssertTrue(qobuz.waitForExistence(timeout: 10), "the Services rows never appeared")
        scrollTo(qobuz, in: app)
    }

    @MainActor
    private func status(_ app: XCUIApplication, _ key: String) -> XCUIElement {
        app.descendants(matching: .any)["connection.\(key).status"].firstMatch
    }

    @MainActor
    private func tap(_ element: XCUIElement, in app: XCUIApplication) {
        scrollTo(element, in: app)
        element.tap()
    }

    /// Types `text` into the secure link field and submits it with the keyboard's Go key (the Passwords bar above a
    /// secure field's keyboard can cover the Use Link button).
    @MainActor
    private func paste(_ text: String, into field: XCUIElement, app: XCUIApplication) {
        scrollTo(field, in: app)
        field.tap()
        field.typeText(text + "\n")
    }

    @MainActor
    private func assertNoBrowser(_ app: XCUIApplication) {
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertEqual(XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").state, .notRunning)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Scrolls the Settings Form until `element` sits wholly between the sheet's navigation bar and the bottom of the
    /// screen (or the keyboard). `isHittable` alone isn't enough: a row tucked under the bar still reports hittable,
    /// and its tap lands on the bar instead. A row the Form hasn't made yet is swept for, down the Form, then up.
    @MainActor
    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication,
                          file: StaticString = #filePath, line: UInt = #line) {
        let bar = app.navigationBars["Settings"]
        XCTAssertTrue(bar.exists, "Settings isn't open", file: file, line: line)
        var sweep: CGFloat = -1  // a finger moving up brings later rows in
        for attempt in 0..<36 {
            let viewport = visibleForm(app, below: bar)
            let frame = element.exists ? element.frame : .null
            if !frame.isEmpty, frame.minY >= viewport.minY, frame.maxY <= viewport.maxY, element.isHittable {
                return
            }
            let step = viewport.height * 0.4
            let distance: CGFloat
            if frame.isEmpty {
                if attempt == 18 { sweep = 1 }
                distance = sweep * step
            } else if frame.minY < viewport.minY {
                distance = min(step, viewport.minY - frame.minY + 24)
            } else {
                distance = max(-step, viewport.maxY - frame.maxY - 24)
            }
            drag(app, by: distance, in: viewport)
        }
        XCTFail("not on screen below the navigation bar: \(element)", file: file, line: line)
    }

    /// The part of the Settings Form a tap can reach: under its navigation bar, above the keyboard when it's up.
    @MainActor
    private func visibleForm(_ app: XCUIApplication, below bar: XCUIElement) -> CGRect {
        let window = app.windows.firstMatch.frame
        let keyboard = app.keyboards.firstMatch
        let bottom = keyboard.exists ? min(window.maxY, keyboard.frame.minY) : window.maxY
        return CGRect(x: window.minX, y: bar.frame.maxY, width: window.width, height: bottom - bar.frame.maxY)
    }

    /// Moves the Form's content by `distance` points (positive moves it down), holding at the end so it doesn't coast.
    /// Both ends stay inside the visible Form, near its trailing edge, clear of the bar and the rows' controls.
    @MainActor
    private func drag(_ app: XCUIApplication, by distance: CGFloat, in viewport: CGRect) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let x = viewport.maxX - 30
        let start = origin.withOffset(CGVector(dx: x, dy: viewport.midY - distance / 2))
        let end = origin.withOffset(CGVector(dx: x, dy: viewport.midY + distance / 2))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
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
