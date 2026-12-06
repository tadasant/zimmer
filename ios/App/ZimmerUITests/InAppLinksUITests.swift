import XCTest

/// A link to one of this Zimmer's own pages, tapped in a transcript, opens the app's screen for
/// it rather than the web UI in a browser. Against the `-ZimmerFixture` in-memory Zimmer: the
/// router (1040) reports the session it spawned as a full URL on the fixture's own deployment,
/// as agents write them, beside a link to GitHub.
@MainActor
final class InAppLinksUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUp() {
        continueAfterFailure = false
    }

    func test_a_session_link_in_a_transcript_opens_the_session_here() throws {
        let app = launch(["-ZimmerFixtureOpenSession", "1040"])
        XCTAssertTrue(app.navigationBars["#1040"].waitForExistence(timeout: timeout))
        let paragraph = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "markdown.links", "/sessions/1044"))
            .firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: timeout), "the router's report links the session it spawned")
        scrollSessionPageUntilHittable(app, paragraph)
        attachScreenshot(app, named: "in-app-link-before")

        // Through the paragraph's long-press menu, whose Open Link goes through the same handler
        // as a tap on the link: a tap at the centre of a URL that wraps can land on the words
        // beside it. The Zimmer link comes first in the paragraph, so its Open Link is the first.
        let open = pressForMenuInPlace(app, paragraph, offering: "Open Link", timeout: timeout)
        XCTAssertTrue(open.exists, "the menu opens the link")
        open.tap()

        XCTAssertTrue(app.navigationBars["#1044"].waitForExistence(timeout: timeout), "the linked session opens in the app")
        XCTAssertEqual(app.state, .runningForeground, "and the app stays in front: no browser took the link")
        attachScreenshot(app, named: "in-app-link-after")

        // Pushed over the page the link was on, so Back returns to it.
        app.navigationBars["#1044"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["#1040"].waitForExistence(timeout: timeout), "Back returns to the transcript")
    }

    /// Strad's "Open in Zimmer": `zimmer://open?url=<https URL>`. The page is on Lab, the fixture's
    /// second deployment, while Workshop is in front, so the app switches to Lab and opens the
    /// session there rather than handing the link to Safari.
    func test_an_open_link_from_another_app_switches_deployment_and_opens_the_session() throws {
        let app = launch(["-ZimmerFixtureDeployments"])
        XCTAssertTrue(app.descendants(matching: .any)["session.row.1038"].waitForExistence(timeout: timeout), "Workshop's board")
        XCTAssertEqual(app.buttons["deployments.open"].label, "Deployment: Workshop")

        openFromElsewhere(app, "zimmer://open?url=https%3A%2F%2Flab.invalid%2Fsessions%2F4207")

        XCTAssertTrue(app.navigationBars["#4207"].waitForExistence(timeout: timeout), "Lab's session opens in the app")
        XCTAssertEqual(app.state, .runningForeground, "and the app stays in front: no browser took the link")
        attachScreenshot(app, named: "open-url-scheme-lab-session")
        app.navigationBars["#4207"].buttons.firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["session.row.4207"].waitForExistence(timeout: timeout), "on Lab's board")
        XCTAssertTrue(waitForLabel(app.buttons["deployments.open"], "Deployment: Lab"))
    }

    /// `zimmer://sessions/<id>` opens a session on the deployment in front; a link that is not
    /// one of ours, or whose page is not https, does nothing and the app does not crash; and a
    /// page on a deployment this phone does not have opens in the browser.
    func test_a_bare_session_link_opens_here_and_a_malformed_one_is_ignored() throws {
        let app = launch([])
        XCTAssertTrue(app.descendants(matching: .any)["session.row.1038"].waitForExistence(timeout: timeout), "the board")

        openFromElsewhere(app, "zimmer://open?url=javascript%3Aalert(1)")
        openFromElsewhere(app, "zimmer://open")
        openFromElsewhere(app, "zimmer://nonsense/at/all")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(app.descendants(matching: .any)["session.row.1038"].waitForExistence(timeout: timeout), "still on the board")

        openFromElsewhere(app, "zimmer://sessions/1044")
        XCTAssertTrue(app.navigationBars["#1044"].waitForExistence(timeout: timeout), "the session opens in the app")
        XCTAssertEqual(app.state, .runningForeground)
        attachScreenshot(app, named: "open-url-scheme-bare-session")

        // A page on a deployment that is not on this phone is the browser's, as it would have
        // been without the app: Safari comes to the front.
        openFromElsewhere(app, "zimmer://open?url=https%3A%2F%2Felsewhere.invalid%2Fsessions%2F1")
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: timeout), "the browser took the page")
        XCTAssertNotEqual(app.state, .runningForeground, "and the app is no longer in front")
    }

    /// As another app would: the system hands the URL to the app registered for its scheme. iOS
    /// may ask first whether to open Zimmer; that prompt is the system's, and is accepted.
    private func openFromElsewhere(_ app: XCUIApplication, _ raw: String) {
        app.open(URL(string: raw)!)
        let prompt = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if prompt.waitForExistence(timeout: 2) { prompt.tap() }
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ZimmerFixture"] + arguments
        app.launch()
        return app
    }

    private func attachScreenshot(_ app: XCUIApplication, named name: String) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        // Beside the result bundle too, where a pull request can take it from the artifact.
        if let directory = ProcessInfo.processInfo.environment["ZIMMER_UI_TEST_ARTIFACTS"], !directory.isEmpty {
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("test-\(name).png"))
        }
    }
}
