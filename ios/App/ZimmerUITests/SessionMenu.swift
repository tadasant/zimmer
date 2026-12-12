import XCTest

extension XCTestCase {
    /// Opens the session page's menu, taps each of `path` in turn (an item, or a submenu and
    /// then an item in it), and returns once `shown`, something the last tap brings up, is
    /// there. A tap that brings nothing up is tried again, up to three times.
    ///
    /// The session menu is taller than the part of it drawn over the page (on the CI simulator
    /// that part ends near y=616 of 912), and "Model" and the catalog submenu sit below it: on
    /// main's run 47725337636, "Model: opus" was laid out at y=821. A plain tap leaves it to
    /// XCUITest's scroll-to-visible, which sometimes fails, and then XCUITest taps anyway at
    /// hit point {-1, -1}. The menu closes with nothing chosen. That happened in both attempts
    /// of main's run 47734148511 (board shard), and the hierarchy captured after the first
    /// shows the session page with no sheet over it. So each item is dragged into the drawn
    /// part of the menu before it is tapped (`dragIntoMenuView`), and a tap that still brings
    /// nothing up is tried again. On a retry, the tap starts from the deepest item in `path`
    /// that is still on screen, so a menu or submenu that is already open is not closed by
    /// tapping its parent again. The last try waits the whole `timeout` for something that is
    /// merely slow.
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
                // Only the session menu itself runs past the drawn part. A submenu is a short list
                // that does not scroll, where a drag would scrub to, and choose, the row under it.
                if index == 0 { dragIntoMenuView(app, items[index], path[index]) }
                items[index].tap()
            }
            if reached, shown.waitForExistence(timeout: last ? timeout : 5) { return }
            if reached { missing = "\(shown)" }
        }
        XCTFail("\(path.joined(separator: " > ")): \(missing) never came up after \(attempts) tries")
    }

    /// Drags the open session menu until `item` lies in the part of it drawn over the page, the
    /// top two thirds of the screen, and records where it ended up. The frame is read from one snapshot,
    /// and not from `isHittable`, which fails the test ("Activation point invalid") for a row
    /// that is in the tree but not laid out (see CarplayFitUITests.pickerFrame). The drag is
    /// TranscriptParityUITests.menuItem's, which runs on this same menu: it starts halfway down
    /// the drawn part and ends near its top, then holds, so it scrolls the list without a fling
    /// and does not release over the page, which would close the menu.
    @MainActor
    private func dragIntoMenuView(_ app: XCUIApplication, _ item: XCUIElement, _ title: String) {
        let screen = app.frame
        // The drawn part of the menu ends near y=616 of 912 on the CI simulator.
        let drawnMenuFraction: CGFloat = 2.0 / 3.0
        let bottom = screen.minY + screen.height * drawnMenuFraction
        func frame() -> CGRect? {
            guard let frame = try? item.snapshot().frame, !frame.isEmpty else { return nil }
            return frame
        }
        var drags = 0
        while drags < 4, let current = frame(), current.maxY > bottom {
            let list = app.collectionViews.containing(NSPredicate(format: "label == %@", title)).firstMatch
            // Without the menu's list there is nowhere known to be safe to drag: a press below
            // the drawn menu lands on the page and closes it. XCUITest's own scroll is left to it.
            guard let listFrame = try? list.snapshot().frame, !listFrame.isEmpty else { break }
            let top = max(listFrame.minY, screen.minY)
            let span = screen.maxY - top
            // The press starts inside the drawn part however low the list begins, and the drag
            // covers at least 100 points or is not made.
            let start = min(top + span * 0.5, bottom - 40)
            let end = top + span * 0.1
            guard start - end >= 100 else { break }
            func point(_ y: CGFloat) -> XCUICoordinate {
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: current.midX, dy: y))
            }
            point(start).press(forDuration: 0.1, thenDragTo: point(end), withVelocity: .default, thenHoldForDuration: 0.3)
            drags += 1
        }
        XCTContext.runActivity(named: "\(title) at \(frame().map { "\($0)" } ?? "no frame") after \(drags) drag(s)") { _ in }
    }
}
