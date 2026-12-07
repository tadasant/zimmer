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
        precondition(!path.isEmpty, "a menu path names at least one item")
        let actions = app.buttons["detail.actions"]
        let items = path.map { app.buttons[$0].firstMatch }
        let attempts = 3
        var missing = path[0]
        for attempt in 1...attempts {
            let last = attempt == attempts
            // A sheet that was merely slow to land after the last try is the one asked for.
            if shown.waitForExistence(timeout: attempt == 1 ? 0 : 2) { return }
            // Resume from the deepest item on screen. Its child is given a moment first: tapping
            // an open submenu's header again would close it.
            var next = items.lastIndex(where: { $0.exists }) ?? -1
            if next >= 0, next < items.count - 1, items[next + 1].waitForExistence(timeout: 2) { next += 1 }
            if next < 0 {
                XCTAssertTrue(actions.waitForExistence(timeout: timeout), "the session menu's button")
                actions.tap()
                next = 0
            }
            // Every step is a soft wait, so a lost tap on a submenu is tried again like any other.
            var reached = true
            for index in next..<items.count {
                guard items[index].waitForExistence(timeout: last ? timeout : (index == 0 ? 10 : 5)) else {
                    missing = path[index]
                    reached = false
                    break
                }
                items[index].tap()
            }
            if reached, shown.waitForExistence(timeout: last ? timeout : 5) { return }
            if reached { missing = "\(shown)" }
        }
        XCTFail("\(path.joined(separator: " > ")): \(missing) never came up after \(attempts) tries")
    }
}
