import XCTest

extension XCTestCase {
    /// A board row's long press, until its menu offers `item`, which it returns. Every test
    /// that opens a row's menu goes through here rather than pressing once.
    ///
    /// Under load a 1.2-second press can land as a tap, which opens the session instead, or
    /// while the last menu is still closing, which opens nothing. CI recordings show the first,
    /// once with a press that took 11 seconds to deliver and a session page that took longer
    /// still to offer its back button. So a press that brings no menu comes back to the board
    /// if it left it, and presses again; a menu that turns up before the next press is taken,
    /// and the last press waits the whole `timeout` for a menu that is merely slow. `prepare`
    /// runs before each press: a scroll that keeps the row clear of the navigation bar, say.
    ///
    /// A press whose accessibility query timed out (see `absorbingAXIPCTimeout`) never reached
    /// the row, so it does not count as one of the presses: it is made again, once.
    ///
    /// Returns the menu item, which does not exist when every press missed: assert on it.
    @MainActor
    func pressForMenu(_ app: XCUIApplication, _ row: XCUIElement, offering item: String,
                      timeout: TimeInterval = 20, prepare: @MainActor () -> Void = {}) -> XCUIElement {
        let button = app.buttons[item].firstMatch
        let attempts = 3
        var presses = 0
        var timedOut = false
        while presses < attempts {
            // Only a session page has a back button called Sessions: the board's own title is not a button.
            let back = app.navigationBars.buttons["Sessions"]
            if presses > 0 || timedOut {
                // A menu that came after the last wait gave up is the menu asked for.
                if button.exists { return button }
                // A press that landed as a tap can still be pushing the session page, with the
                // row on the board, and the page shows "Loading session…" with no back button
                // until its read returns. So the row is given a moment to leave, and once it has,
                // the back button is waited for rather than looked for once.
                let leftBoard = back.exists || waitForDisappearance(row, timeout: 3)
                if leftBoard, !back.exists, !back.waitForExistence(timeout: timeout) {
                    XCTAssertFalse(app.staticTexts["Loading session…"].exists,
                                   "the session a press opened was still loading after \(Int(timeout)) seconds")
                }
            }
            if presses > 0 || timedOut, back.exists {
                back.tap()
                // The page has gone, not merely started to: a press during the pop lands on nothing.
                XCTAssertTrue(waitForDisappearance(back, timeout: timeout), "back on the board after a press that opened the session")
                XCTAssertTrue(row.waitForExistence(timeout: timeout))
            }
            prepare()
            if timedOut {
                row.press(forDuration: 1.2)
            } else if !absorbingAXIPCTimeout({ ZimmerPress(row, 1.2) }) {
                timedOut = true
                continue
            }
            presses += 1
            if button.waitForExistence(timeout: presses == attempts ? timeout : 5) { return button }
        }
        return button
    }

    /// `pressForMenu` for an element that stays where it is when a press misses: a paragraph
    /// whose context menu offers its links, say, with no page to come back from. Presses until
    /// the menu offers `item`, which it returns. A press that lands as a tap on one of the
    /// paragraph's links opens it, and the next press then fails on an element that has gone:
    /// no worse than one press, and not recovered from.
    ///
    /// Under load a synthesised press can bring nothing at all. On main's run 43330313836
    /// (session-page shard, a test that took 82 seconds against 29 on a green run) the status
    /// summary's paragraph was on screen and idle, XCUITest synthesised a 1.5-second press on
    /// it, and the recording shows not a pixel change from the press to the end of the
    /// 20-second wait: no lift, no menu. A menu that turns up before the next press is taken,
    /// and the last press waits the whole `timeout` for a menu that is merely slow.
    ///
    /// Returns the menu item, which does not exist when every press missed: assert on it.
    @MainActor
    func pressForMenuInPlace(_ app: XCUIApplication, _ element: XCUIElement, offering item: String,
                             timeout: TimeInterval = 20) -> XCUIElement {
        let button = app.buttons[item].firstMatch
        let attempts = 3
        var presses = 0
        var timedOut = false
        while presses < attempts {
            // A menu that came after the last wait gave up is the menu asked for.
            if (presses > 0 || timedOut), button.exists { return button }
            if timedOut {
                element.press(forDuration: 1.5)
            } else if !absorbingAXIPCTimeout({ ZimmerPress(element, 1.5) }) {
                timedOut = true
                continue
            }
            presses += 1
            if button.waitForExistence(timeout: presses == attempts ? timeout : 5) { return button }
        }
        return button
    }

    /// Runs `action`, an XCUIElement action, and returns false when XCUITest's own
    /// accessibility IPC timed out under it, recording that as an expected failure rather than
    /// failing the test. Every other issue the action records fails the test as it would have.
    ///
    /// Before it synthesises a press, XCUITest checks for interrupting elements, a system alert
    /// say, by asking SpringBoard which applications are focused. On a loaded CI simulator that
    /// one call has hung for its whole 60-second IPC timeout and come back
    /// `kAXErrorIPCTimeout` ("Failed to get list of active applications"), with the app idle
    /// and the row on screen. The same call returned in 20 ms for the rest of the run
    /// (actions/runs/41371175993, session-page shard). XCTest can also give up on the call first,
    /// at 65 seconds, and then the same failure says `Timed out while fetching attributes` instead
    /// (actions/runs/51056430832, photos shard). Nothing was pressed. The app did nothing
    /// wrong, and pressing again is the honest answer.
    ///
    /// The waits and taps around the action run the same check
    /// unguarded: this covers the presses, and `AccountUITests`' drags, where the hang was seen.
    @MainActor
    func absorbingAXIPCTimeout(_ action: @MainActor () -> Void) -> Bool {
        absorbingFailure("XCUITest's accessibility IPC to the simulator timed out; the action is retried", where: { text in
            text.contains("Failed to get list of active applications")
                && (text.contains("kAXErrorIPCTimeout") || text.contains("Timed out while fetching attributes"))
        }, action)
    }

    /// Runs `action`, and returns false when it recorded an issue whose text `matches`, which is
    /// kept as an expected failure. Every other issue fails the test.
    ///
    /// XCTest throws after an XCUITest action fails, and Swift cannot catch it, so `action` must
    /// make its call through `ZimmerScreenshot`, `ZimmerPress` or `ZimmerDrag`, which do. A plain
    /// call would end the test there with its failure absorbed, so that the test passed with the
    /// rest of it unrun: the teardown block fails a test that happens to. `continueAfterFailure`
    /// is held true for an issue recorded without a throw. An unmatched issue under it still fails
    /// the test, but the test goes on until a failure outside this: a press that fails for real can be
    /// made again by the helpers above, with the test already failed.
    @MainActor
    func absorbingFailure(_ explanation: String, where matches: @escaping @Sendable (String) -> Bool,
                          _ action: @MainActor () -> Void) -> Bool {
        let absorbed = Flag()
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        options.issueMatcher = { issue in
            let text = [issue.compactDescription, issue.detailedDescription ?? "",
                        issue.associatedError.map { String(describing: $0) } ?? ""].joined(separator: " ")
            let matched = matches(text)
            if matched { absorbed.raised = true }
            return matched
        }
        let stopsOnFailure = !continueAfterFailure
        continueAfterFailure = true
        defer { continueAfterFailure = !stopsOnFailure }
        let returned = Flag()
        addTeardownBlock {
            XCTAssertTrue(returned.raised, "XCTest ended the test inside absorbingFailure, so the rest of it never ran")
        }
        XCTExpectFailure(explanation, options: options) {
            action()
        }
        returned.raised = true
        return !absorbed.raised
    }
}

/// Set by the test, or from the issue matcher, which XCTest calls on the thread that records the
/// issue: the test's own, inside `XCTExpectFailure`'s block. So nothing reads it concurrently.
private final class Flag: @unchecked Sendable {
    var raised = false
}

/// `absorbingAXIPCTimeout`, against issues recorded by hand and one press that really fails, to
/// show the test goes on after it. The timeout itself has not been made to happen on demand.
/// Nothing here launches the app, so it costs the shard a second.
@MainActor
final class RowLongPressUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func test_the_test_goes_on_after_a_press_that_failed() {
        // A press that really fails, because XCTest does not throw after an `XCTFail`. Had it
        // ended the test here, `absorbingFailure`'s teardown block would fail it.
        let absent = XCUIApplication(bundleIdentifier: "com.tadasant.zimmer.absent")
        XCTAssertFalse(absorbingFailure("an app that is not running cannot be pressed", where: { $0.contains("is not running") }) {
            ZimmerPress(absent, 0.1)
        })
    }

    func test_an_ax_ipc_timeout_is_absorbed_and_reported() {
        var ran = false
        let clean = absorbingAXIPCTimeout {
            XCTFail("Failed to get list of active applications: Accessibility error kAXErrorIPCTimeout from AXUIElementCopyMultipleAttributeValues for 1102")
            ran = true
        }
        XCTAssertTrue(ran, "the test goes on past an absorbed timeout")
        XCTAssertFalse(clean, "a timed-out action reports itself, so the press is made again")
    }

    func test_the_same_timeout_in_xctests_own_words_is_absorbed() {
        XCTAssertFalse(absorbingAXIPCTimeout {
            XCTFail("Failed to get list of active applications: Timed out while fetching attributes 'XC_kAXXCAttributeFocusedApplications'")
        })
    }

    func test_a_query_of_the_app_that_times_out_still_fails() {
        // The app not answering may be the app's fault, so only the question to SpringBoard counts.
        XCTExpectFailure("a timeout that is not SpringBoard's is not absorbed") {
            _ = absorbingAXIPCTimeout { XCTFail("Failed to get matching snapshots: Timed out while fetching attributes 'XC_kAXXCAttributeLabel'") }
        }
        XCTExpectFailure("nor is one that comes back as an error code") {
            _ = absorbingAXIPCTimeout { XCTFail("Failed to get matching snapshots: Accessibility error kAXErrorIPCTimeout from AXUIElementCopyMultipleAttributeValues") }
        }
    }

    func test_an_action_that_records_nothing_is_clean() {
        XCTAssertTrue(absorbingAXIPCTimeout {}, "nothing recorded, nothing absorbed")
    }

    func test_any_other_failure_still_fails() {
        // The outer, strict expectation is what catches the inner failure, which it can only
        // do if absorbingAXIPCTimeout let it through. Strict: had nothing reached it, the
        // test would fail.
        XCTExpectFailure("an ordinary failure inside the action is not absorbed") {
            _ = absorbingAXIPCTimeout { XCTFail("the menu offers Promote to Priority") }
        }
    }
}
