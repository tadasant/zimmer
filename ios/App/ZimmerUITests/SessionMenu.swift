import XCTest

extension XCTestCase {
    /// Opens the session page's menu, taps each of `path` in turn (an item, or a submenu and
    /// then an item in it), and returns once `shown`, something the last tap brings up, is
    /// there. A tap that brings nothing up is tried again, up to three times.
    ///
    /// Under load the tap on an item can be lost while the menu is still opening. On main's run
    /// 47734148511 (board shard, attempt 1) XCUITest found "Model: opus" in the just-opened
    /// menu, could not scroll it to visible, computed a hit point of {-1, -1}, and synthesised
    /// the tap anyway. The menu closed with nothing chosen, and the accessibility hierarchy
    /// captured 20 seconds later shows the session page with no sheet over it. A person taps
    /// again, and so does this. On a retry, the tap starts from the deepest item in `path` that
    /// is still on screen, so a menu or submenu that is already open is not closed by tapping
    /// its parent again. The last try waits the whole `timeout` for something that is merely slow.
    ///
    /// Every item in `path` only opens something (a sheet or a submenu). Tapping one again does
    /// not change the session, so a tap that landed slowly costs no more than a second look.
    @MainActor
    func chooseFromSessionMenu(_ app: XCUIApplication, _ path: [String], until shown: XCUIElement,
                               timeout: TimeInterval = 20) {
        let actions = app.buttons["detail.actions"]
        let items = path.map { app.buttons[$0].firstMatch }
        let attempts = 3
        for attempt in 1...attempts {
            let last = attempt == attempts
            if shown.exists { return }
            var next = items.lastIndex(where: \.exists) ?? -1
            if next < 0 {
                XCTAssertTrue(actions.waitForExistence(timeout: timeout), "the session menu's button")
                actions.tap()
                guard items[0].waitForExistence(timeout: last ? timeout : 10) else { continue }
                next = 0
            }
            for item in items[next...] {
                XCTAssertTrue(item.waitForExistence(timeout: timeout), "the session menu offers \(item)")
                item.tap()
            }
            if shown.waitForExistence(timeout: last ? timeout : 5) { return }
        }
        XCTFail("\(path.joined(separator: " > ")) did not bring up \(shown) after \(attempts) tries")
    }
}
