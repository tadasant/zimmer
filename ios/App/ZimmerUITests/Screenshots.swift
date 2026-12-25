import XCTest

extension XCTestCase {
    /// Keeps a picture of `source` with the result, and beside the result bundle as
    /// `test-<name>.png`, where a pull request can take it from the artifact. Every picture a UI
    /// test takes goes through here (`test/config/ios_ui_test_screenshots_test.rb` holds that).
    ///
    /// The picture is evidence and no assertion reads it, so one XCTest never got does not fail
    /// the test: it is asked for twice, and then a note is attached in its place.
    @MainActor
    func attachScreenshot(_ source: any XCUIScreenshotProviding, named name: String) {
        guard let shot = screenshotAskingTwice({ ZimmerScreenshot(source) }) else {
            let note = XCTAttachment(string: "No picture: XCTest did not get one from the simulator. The test's issues say why.")
            note.name = "\(name) (no picture)"
            note.lifetime = .keepAlways
            add(note)
            return
        }
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["ZIMMER_UI_TEST_ARTIFACTS"], !directory.isEmpty {
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("test-\(name).png"))
        }
    }

    /// What `take` returns, asking once more if XCTest timed out waiting for the picture, and nil
    /// if it timed out both times. Each timeout is recorded as an expected failure. Any other
    /// issue `take` records fails the test, and is not asked again.
    ///
    /// On a loaded CI simulator the request has gone unanswered for XCTest's whole 30 seconds,
    /// with the app drawn and idle and every query before it answered in milliseconds
    /// (actions/runs/51692622116, operations shard). XCTest finds the app before it asks for the
    /// app's picture, so an app that does not answer fails with another message, not absorbed.
    ///
    /// Generic so that its own tests need no picture from a simulator that may be stuck.
    @MainActor
    func screenshotAskingTwice<Picture>(_ take: @MainActor () -> Picture?) -> Picture? {
        for _ in 1...2 {
            var shot: Picture?
            let answered = absorbingFailure("XCTest timed out asking the simulator for a picture", where: {
                $0.contains("Failed to get screenshot") && $0.contains("Timed out while requesting screenshot")
            }, { shot = take() })
            if answered { return shot }
        }
        return nil
    }
}

/// The helper, against issues recorded by hand and one real failure: nothing here launches the app.
@MainActor
final class ScreenshotsUITests: XCTestCase {
    private static let timeout = "Failed to get screenshot: Timed out while requesting screenshot."

    private var reachedTheEnd = true

    override func tearDown() {
        XCTAssertTrue(reachedTheEnd, "XCTest ended the test at the picture")
    }

    override func setUp() {
        continueAfterFailure = false
    }

    func test_the_test_goes_on_after_a_picture_that_failed() {
        // A real failure, because XCTest throws after one and not after an `XCTFail`. Without the
        // catch the test would end inside the block and pass, so the end of the test is what
        // `tearDown` looks for.
        reachedTheEnd = false
        let absent = XCUIApplication(bundleIdentifier: "com.tadasant.zimmer.absent")
        XCTExpectFailure("an app that is not running has no picture, and that is not absorbed") {
            XCTAssertNil(screenshotAskingTwice { ZimmerScreenshot(absent) })
        }
        reachedTheEnd = true
    }

    func test_a_picture_that_timed_out_once_is_asked_for_again() {
        var asked = 0
        let shot = screenshotAskingTwice { () -> String? in
            asked += 1
            if asked == 1 { XCTFail(Self.timeout); return nil }
            return "picture"
        }
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(shot, "picture")
    }

    func test_a_picture_that_never_comes_does_not_fail_the_test() {
        var asked = 0
        XCTAssertNil(screenshotAskingTwice { () -> String? in asked += 1; XCTFail(Self.timeout); return nil })
        XCTAssertEqual(asked, 2, "asked for twice, and no more")
    }

    func test_any_other_failure_taking_a_picture_still_fails() {
        // Strict: had the inner failure been absorbed, this expectation would fail the test.
        for message in ["Failed to get screenshot: the application is not running",
                        "Failed to get matching snapshots: Timed out while evaluating UI query."] {
            var asked = 0
            XCTExpectFailure("not the picture request timing out, so not absorbed") {
                _ = screenshotAskingTwice { () -> String? in asked += 1; XCTFail(message); return nil }
            }
            XCTAssertEqual(asked, 1, "a real failure is not asked again")
        }
    }
}
