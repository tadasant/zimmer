import XCTest

extension XCTestCase {
    /// How long an app whose launch XCTest gave up on has to turn up. In
    /// actions/runs/51761694426/attempts/1 it did 17 seconds after XCTest gave up.
    private static var lateLaunch: TimeInterval { 90 }

    /// `app.launch()`, riding out an `xcodebuild` that is slow to take the launch on. Every UI test
    /// launches the app through here (`test/config/ios_ui_test_launches_test.rb` holds that).
    ///
    /// XCTest asks `xcodebuild`, on the Mac, to launch the app, and fails the test if the request is not
    /// acknowledged in 60 seconds: `Timed out while launching application via Xcode.` `xcodebuild`
    /// acknowledges it before it installs or starts the app, so that failure says nothing about the app.
    /// On a loaded CI Mac the acknowledgement has taken 60.8 seconds, against 25 at most in the green
    /// runs around it, and `xcodebuild` then went on to launch the app with nobody waiting
    /// (actions/runs/51761694426/attempts/1, carplay).
    ///
    /// So after that one failure the app gets `lateLaunch` to arrive, and the test fails if it does not.
    /// It is not launched again: that would end the process on its way, and CarPlay connects its scene
    /// only to the first. Any other failure to launch fails the test. An app that crashes or hangs as it
    /// starts fails the test's next look at it: arriving late is no assertion, and the test's own still run.
    @MainActor
    func launchApp(_ app: XCUIApplication) {
        launching({ ZimmerLaunch(app) }, arrives: { app.wait(for: .runningForeground, timeout: Self.lateLaunch) })
    }

    /// `launchApp`'s order of things, apart from the app so that its own tests need none.
    @MainActor
    func launching(_ launch: @MainActor () -> Void, arrives: @MainActor () -> Bool) {
        let acknowledged = absorbingFailure("xcodebuild took over a minute to acknowledge the launch", where: {
            $0.contains("Failed to launch") && $0.contains("Timed out while launching application via Xcode")
        }, launch)
        guard !acknowledged else { return }
        XCTAssertTrue(arrives(), "xcodebuild was slow to acknowledge the launch, and the app never came up")
    }
}

/// The helper, against issues recorded by hand and one real failure: nothing here launches Zimmer.
@MainActor
final class LaunchUITests: XCTestCase {
    private static let timeout = "Failed to launch com.tadasant.zimmer via Xcode: Timed out while launching application via Xcode."

    override func setUp() {
        continueAfterFailure = false
    }

    func test_an_app_that_arrives_after_the_timeout_does_not_fail_the_test() {
        var waited = false
        launching({ XCTFail(Self.timeout) }, arrives: { waited = true; return true })
        XCTAssertTrue(waited, "the app is waited for")
    }

    func test_an_app_that_never_arrives_fails() {
        XCTExpectFailure("the timeout is absorbed, and an app that never comes up is not") {
            launching({ XCTFail(Self.timeout) }, arrives: { false })
        }
    }

    func test_a_launch_that_is_acknowledged_is_left_alone() {
        launching({}, arrives: { XCTFail("nothing to wait for"); return false })
    }

    func test_any_other_failure_to_launch_still_fails() {
        // Strict: had the failure been absorbed, this expectation would fail the test.
        for message in ["Failed to launch com.tadasant.zimmer: The request was denied by service delegate (SBMainWorkspace).",
                        "Failed to get matching snapshots: Timed out while evaluating UI query."] {
            var waited = false
            XCTExpectFailure("not xcodebuild's acknowledgement timing out, so not absorbed") {
                launching({ XCTFail(message) }, arrives: { waited = true; return true })
            }
            XCTAssertFalse(waited, "a real failure is not waited out")
        }
    }

    func test_an_app_that_cannot_launch_fails_and_the_test_goes_on() {
        // A real failure, because XCTest does not throw after an `XCTFail`. Had it ended the test
        // here, `absorbingFailure`'s teardown block would fail it.
        let absent = XCUIApplication(bundleIdentifier: "com.tadasant.zimmer.absent")
        XCTExpectFailure("an app that is not installed cannot launch, and that is not absorbed") {
            launchApp(absent)
        }
    }
}
