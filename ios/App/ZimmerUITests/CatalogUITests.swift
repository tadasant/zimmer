import XCTest

/// Slice 4: the full new-session form, and a session's model and skills, against the
/// `-ZimmerFixture` in-memory Zimmer.
@MainActor
final class CatalogUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    override func setUp() {
        continueAfterFailure = false
    }

    func test_the_full_form_starts_a_session_on_the_roots_defaults_and_opens_it() throws {
        let app = launch(["-ZimmerFixtureNewSession"])
        let prompt = app.descendants(matching: .any)["newsession.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: timeout))
        // The root's defaults are already chosen. The Artifacts rows are below the fold, and a
        // form row off screen is not in the accessibility tree, so scroll to them.
        // The row's value, wherever the form puts it (its label or its value).
        let chosen = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '2 chosen' OR value CONTAINS '2 chosen'")).firstMatch
        for _ in 0..<4 where !chosen.exists { app.swipeUp() }
        XCTAssertTrue(chosen.waitForExistence(timeout: timeout), "the root's two default skills are chosen")
        for _ in 0..<4 where !prompt.isHittable { app.swipeDown() }
        prompt.tap()
        prompt.typeText("Rotate the staging deploy key")
        app.buttons["newsession.create"].tap()

        let title = app.staticTexts["detail.title"]
        XCTAssertTrue(title.waitForExistence(timeout: timeout))
        XCTAssertEqual(title.label, "Rotate the staging deploy key")
        XCTAssertTrue(app.descendants(matching: .any)["detail.metadata"].label.contains("opus"))
    }

    func test_a_sessions_model_and_skills_change_from_its_menu() throws {
        let app = launch(["-ZimmerFixtureOpenSession", "1038"])
        XCTAssertTrue(app.buttons["detail.actions"].waitForExistence(timeout: timeout))

        // Model and the catalog submenu sit below the part of 1038's menu drawn over the page;
        // chooseFromSessionMenu drags each into view before it taps it.
        let sonnet = app.buttons["model.sonnet"]
        chooseFromSessionMenu(app, ["Model: opus"], until: sonnet)
        sonnet.tap()
        XCTAssertTrue(waitForLabelContaining(app.descendants(matching: .any)["detail.metadata"], "sonnet"))

        // From the session menu's submenu, an item a kind.
        let catalog = "Modify MCP Servers, Skills, Hooks, Plugins"
        let skill = app.buttons["catalog.item.open-pr"]
        chooseFromSessionMenu(app, [catalog, "Modify Skills (0)"], until: skill)
        skill.tap()
        app.buttons["catalog.save"].tap()
        XCTAssertTrue(waitForToast(app, saying: "Skills updated", on: "followup.notice"), "the change is confirmed")

        chooseFromSessionMenu(app, [catalog], until: app.buttons["Modify Skills (1)"].firstMatch)
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ZimmerFixture"] + arguments
        launchApp(app)
        return app
    }
}
