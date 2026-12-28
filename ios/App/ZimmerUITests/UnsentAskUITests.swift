import XCTest

/// The words of an *Ask Zimmer* run that failed, over the board's Quick Router bar. Shortcuts
/// cannot be driven from a UI test, so `-ZimmerFixtureUnsentAsk` stands in for the failed run.
@MainActor
final class UnsentAskUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUp() {
        continueAfterFailure = false
    }

    func test_the_words_go_back_in_the_box_and_start_a_session() throws {
        let app = launch()
        let use = app.buttons["unsent.use"]
        XCTAssertTrue(use.waitForExistence(timeout: timeout), "the unsent words are on the board")
        XCTAssertEqual(app.staticTexts["unsent.words"].label, "Rotate the staging deploy key")
        attachScreenshot(app, named: "ask-zimmer-unsent")

        use.tap()
        XCTAssertTrue(waitForDisappearance(use))
        let field = app.descendants(matching: .any)["quickrouter.bar.field"]
        XCTAssertEqual(field.value as? String, "Rotate the staging deploy key")
        app.buttons["quickrouter.bar.start"].tap()
        XCTAssertTrue(app.staticTexts["detail.title"].waitForExistence(timeout: timeout))

        app.navigationBars.buttons["Sessions"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: timeout))
        XCTAssertFalse(use.exists, "sent, so no longer unsent")
    }

    func test_the_words_can_be_discarded() throws {
        let app = launch()
        let discard = app.buttons["unsent.discard"]
        XCTAssertTrue(discard.waitForExistence(timeout: timeout))
        discard.tap()
        XCTAssertTrue(waitForDisappearance(discard))
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ZimmerFixture", "-ZimmerFixtureUnsentAsk"]
        launchApp(app)
        return app
    }
}
