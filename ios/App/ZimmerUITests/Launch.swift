import XCTest

extension XCTestCase {
    /// How long an app whose launch XCTest gave up on has to turn up. In
    /// actions/runs/51761694426/attempts/1 it did 17 seconds after XCTest gave up.
    private static var lateLaunch: TimeInterval { 90 }

    /// How long an app XCTest gave up on ending has to be gone. In
    /// actions/runs/52385517317/attempts/1 XCTest heard that it was 12 seconds after it gave up.
    private static var lateEnd: TimeInterval { 60 }

    /// `app.launch()`, riding out an `xcodebuild` that is slow to take on either half of it. Every UI
    /// test launches the app through here, and ends a running one by launching it again
    /// (`test/config/ios_ui_test_launches_test.rb` holds that).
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
    ///
    /// Before that, XCTest has `xcodebuild` end the app the last test left running, and fails the test if
    /// it has not heard in 60 seconds that it ended: `Failed to terminate com.tadasant.zimmer`. It then
    /// launches nothing. `xcodebuild` has taken the request on 57 seconds late, and ended the app at
    /// once (actions/runs/52385517317/attempts/1, board). So after that failure the app is
    /// launched again, once: no process is on its way to be ended by it. `xcodebuild` takes the new
    /// request on after the one to end the old app. An old app XCTest still counts as running gets
    /// `lateEnd` to be gone first, though with `xcodebuild` frozen XCTest counted it gone at once.
    /// One that stays, or a second failure to end it, fails the test.
    @MainActor
    func launchApp(_ app: XCUIApplication) {
        launching({ ZimmerLaunch(app) },
                  ended: { app.wait(for: .notRunning, timeout: Self.lateEnd) },
                  arrives: { app.wait(for: .runningForeground, timeout: Self.lateLaunch) })
    }

    /// `launchApp`'s order of things, apart from the app so that its own tests need none.
    @MainActor
    func launching(_ launch: @MainActor () -> Void, again: Bool = false,
                   ended: @MainActor () -> Bool, arrives: @MainActor () -> Bool) {
        let ending = Flag()
        let acknowledged = absorbingFailure("xcodebuild took over a minute to end the last app, or to acknowledge the launch", where: {
            if !again && $0.contains("Failed to terminate com.tadasant.zimmer:") {
                ending.raised = true
                return true
            }
            return $0.contains("Failed to launch") && $0.contains("Timed out while launching application via Xcode")
        }, launch)
        guard !acknowledged else { return }
        guard ending.raised else {
            XCTAssertTrue(arrives(), "xcodebuild was slow to acknowledge the launch, and the app never came up")
            return
        }
        guard ended() else {
            XCTFail("xcodebuild was slow to end the app the last test left running, and it never went away")
            return
        }
        launching(launch, again: true, ended: ended, arrives: arrives)
    }
}

/// The helper, against issues recorded by hand and one real failure: nothing here launches Zimmer.
@MainActor
final class LaunchUITests: XCTestCase {
    private static let timeout = "Failed to launch com.tadasant.zimmer via Xcode: Timed out while launching application via Xcode."
    private static let stillRunning = "Failed to terminate com.tadasant.zimmer:8914: Failed to terminate com.tadasant.zimmer:0"

    override func setUp() {
        continueAfterFailure = false
    }

    func test_an_app_that_arrives_after_the_timeout_does_not_fail_the_test() {
        var waited = false
        launching({ XCTFail(Self.timeout) }, ended: { notAsked() }, arrives: { waited = true; return true })
        XCTAssertTrue(waited, "the app is waited for")
    }

    func test_an_app_that_never_arrives_fails() {
        var launches = 0
        var ended = false
        XCTExpectFailure("the timeout is absorbed, and an app that never comes up is not") {
            launching({ launches += 1; XCTFail(Self.timeout) }, ended: { ended = true; return true }, arrives: { false })
        }
        XCTAssertFalse(ended, "nothing was being ended")
        XCTAssertEqual(launches, 1, "launching it again would end the one on its way")
    }

    func test_a_launch_that_is_acknowledged_is_left_alone() {
        launching({}, ended: { notAsked() }, arrives: { notAsked() })
    }

    func test_an_app_slow_to_end_is_waited_for_and_launched_once_more() {
        var steps: [String] = []
        launching({ steps.append("launch"); if steps.count == 1 { XCTFail(Self.stillRunning) } },
                  ended: { steps.append("ended"); return true }, arrives: { notAsked() })
        XCTAssertEqual(steps, ["launch", "ended", "launch"])
    }

    func test_an_app_that_never_ends_fails_and_is_not_launched_again() {
        var launches = 0
        var waited = false
        XCTExpectFailure("the first failure to end it is absorbed, and an app that stays is not") {
            launching({ launches += 1; XCTFail(Self.stillRunning) }, ended: { false }, arrives: { waited = true; return true })
        }
        XCTAssertFalse(waited, "nothing was launched to wait for")
        XCTAssertEqual(launches, 1)
    }

    func test_a_second_failure_to_end_the_app_fails() {
        var launches = 0
        var waited = false
        XCTExpectFailure("only the first failure to end it is absorbed") {
            launching({ launches += 1; XCTFail(Self.stillRunning) }, ended: { true }, arrives: { waited = true; return true })
        }
        XCTAssertFalse(waited, "nothing was launched to wait for")
        XCTAssertEqual(launches, 2)
    }

    func test_the_launch_after_a_slow_end_is_held_to_the_same_rules() {
        for (message, arrives) in [(Self.timeout, false), ("Failed to launch com.tadasant.zimmer: The request was denied.", true)] {
            var launches = 0
            XCTExpectFailure("a launch that fails after a slow end is not absorbed") {
                launching({ launches += 1; XCTFail(launches == 1 ? Self.stillRunning : message) }, ended: { true }, arrives: { arrives })
            }
            XCTAssertEqual(launches, 2)
        }
    }

    func test_any_other_failure_to_launch_still_fails() {
        // Strict: had the failure been absorbed, this expectation would fail the test.
        for message in ["Failed to launch com.tadasant.zimmer: The request was denied by service delegate (SBMainWorkspace).",
                        "Failed to terminate com.apple.Preferences:8914: Failed to terminate com.apple.Preferences:0",
                        "Failed to get matching snapshots: Timed out while evaluating UI query."] {
            var launches = 0
            var waited = false
            XCTExpectFailure("not one of xcodebuild's two, so not absorbed") {
                launching({ launches += 1; XCTFail(message) }, ended: { waited = true; return true }, arrives: { waited = true; return true })
            }
            XCTAssertFalse(waited, "a real failure is not waited out")
            XCTAssertEqual(launches, 1, "nor launched again")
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

    /// For a wait that should not happen. Not for use inside `XCTExpectFailure`, which would take its failure.
    private func notAsked() -> Bool {
        XCTFail("nothing to wait for")
        return false
    }
}
