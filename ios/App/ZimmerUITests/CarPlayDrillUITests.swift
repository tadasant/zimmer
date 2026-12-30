import XCTest

/// The CarPlay drill: Zimmer opened in the iOS Simulator's CarPlay window and driven through
/// the car's app: it opens on Continue, New and Voice settings; Voice settings opens the panel with
/// no call, and Done goes back to the tiles; Continue goes to the call screen, which shows the
/// gear; the car is unplugged from under that call, by the Simulator's own menu, the phone lands on
/// it, and plugged back in the call is on the car again; the gear's closure
/// (run by the fixture: no tap of XCUITest's reaches the gear itself) opens the voice settings,
/// which show what a voice call left behind, change it and reset it, and the call comes back; and
/// a call that cannot connect fails, retries and puts the call screen up and down again and
/// again, gives up and says so on a tile beside New; New is one tap to a call of its own; and a
/// conversation ended on the phone leaves only New. After every step Zimmer must still be running, and no call
/// screen may be left over a car with no call: those are the changes CarPlay turns into an
/// exception, and a crash, as it did in a car (#1410).
///
/// The CarPlay window is a second display that only the Simulator app's menu can switch on,
/// so `ios/bin/ui-test --carplay` opens it and sets `ZIMMER_UI_TEST_CARPLAY`. Without that
/// the class skips, so a smoke run that names this file is not red for want of a car. The
/// call fails because the fixture's Realtime secret points at `realtime.invalid`: the drill
/// needs no microphone, no network and no OpenAI key. `-ZimmerFixtureMicrophoneUnanswered` holds
/// every call's microphone on a permission prompt nobody answers, with no system alert drawn: a
/// real one was answered Don't Allow by XCUITest's interruption handling whenever a tap found it
/// up, and from then on New gave up at once on the microphone instead of retrying.
///
/// CarPlay's screens are drawn by the system's `CarPlayTemplateUIHost`, not by Zimmer, so the
/// queries go through that app; the home screen the icon is on is `CarPlayApp`.
@MainActor
final class CarPlayDrillUITests: XCTestCase {
    private let timeout: TimeInterval = 20
    /// When the fixture runs the gear's closure after the reconnected call screen goes up:
    /// `CarPlayLive.drillPressesTheGear`'s 25 seconds.
    private static let fixtureGearDelay: TimeInterval = 25
    /// How long past `lostTap` the car has to show the answer to a tap Zimmer heard. It has taken 52
    /// seconds from the tap in
    /// [run 48126264435, attempt 2](https://github.com/tadasant/zimmer/actions/runs/48126264435/attempts/2)
    /// and 65 in [run 52700937248, attempt 2](https://github.com/tadasant/zimmer/actions/runs/52700937248/attempts/2).
    /// See limitations.md, "CarPlay's host can stop answering in the drill".
    private static let hostStall: TimeInterval = 75
    /// The same, for the voice settings the gear opens over a call. The host has held that panel back
    /// for 51 seconds in
    /// [run 51066700156, attempt 2](https://github.com/tadasant/zimmer/actions/runs/51066700156/attempts/2)
    /// and 60 in [run 51092796047](https://github.com/tadasant/zimmer/actions/runs/51092796047),
    /// each time drawing it once the drill had given up.
    private static let panelStall: TimeInterval = 90
    /// How long after the tap on its icon Zimmer's scene may connect. A stall that held the simulator
    /// silent from the tap on has made it 46 seconds, in
    /// [run 52700937248, attempt 1](https://github.com/tadasant/zimmer/actions/runs/52700937248/attempts/1).
    private static let connectStall: TimeInterval = 90
    /// How long a tap has to change the screen before the drill asks whether Zimmer heard it. The
    /// app answers a tap it takes within a fraction of a second, though the host can stall longer
    /// before it draws the answer (`hostStall`).
    private static let lostTap: TimeInterval = 15
    /// How long after finding Zimmer's icon on the CarPlay home screen the drill looks for it again
    /// before tapping it: a grid on its way out can still be in the tree when the icon is found
    /// (`openInTheCar`).
    private static let iconSettles: TimeInterval = 3
    /// How long the phone may take to land on the call, counted from when the drill asks for the
    /// first unplug. The host can stall the disconnect itself for over a minute: in
    /// [run 44939231478](https://github.com/tadasant/zimmer/actions/runs/44939231478) the app
    /// logged `carplay scene disconnected` about 65 seconds after the first click, and the phone
    /// landed `LiveHandover.settle` and one half-second look after that, about 73 seconds after
    /// the drill asked, and 46 after the second click.
    private static let carGone: TimeInterval = 90
    private var zimmer: XCUIApplication!
    private let dashboard = XCUIApplication(bundleIdentifier: "com.apple.CarPlayApp")
    private let car = XCUIApplication(bundleIdentifier: "com.apple.CarPlayTemplateUIHost")

    override func setUpWithError() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard environment["ZIMMER_UI_TEST_CARPLAY"] == "1" else {
            throw XCTSkip("needs the Simulator's CarPlay window: run it with ios/bin/ui-test --carplay")
        }
    }

    // MARK: - The drill

    /// The car app, in order, in one Zimmer process: CarPlay connects a scene to the first
    /// process and, in the Simulator, never to one XCUITest relaunches (its window stays blank),
    /// so the steps share one launch rather than one each.
    ///
    /// Mute and End are not pressed. XCUITest finds the voice control template's two action
    /// buttons ("microphone off", "hang up") but computes no hit point for them, and neither an
    /// element tap nor a coordinate tap reaches them, so the drill cannot drive them; the five
    /// states they switch between are `LiveCallScreenTests`', and the rest is driving. Send now,
    /// in Mute's place on Hearing you, is the same: the fixture shows its state and runs its
    /// closure off the main thread.
    ///
    /// `-ZimmerFixtureVoiceTurnedUp` starts the Live settings where voice calls left them on the
    /// call that broke, and holds the first call on Connecting…, so the call screen stays up to
    /// be driven; every call after it fails as fast as ever.
    ///
    /// Nothing but a call ending brings the tiles back to rest, and no call here connects or can
    /// be ended, so the order is what reaches each state: the drill has one tap of Continue, at
    /// rest, and the nothing-to-continue state comes last, by the only route left: a Retry that
    /// finds the conversation gone.
    func test_open_on_continue_and_new_then_the_gear_then_retries_then_new_then_nothing_to_continue() {
        XCTAssertGreaterThanOrEqual(XCUIScreen.screens.count, 2, "the CarPlay window is a second screen, and there is none")
        zimmer = XCUIApplication()
        zimmer.launchArguments = ["-ZimmerFixture", "-ZimmerFixtureVoiceTurnedUp", "-ZimmerFixtureMicrophoneUnanswered"]
        // Empty rather than absent: Zimmer writes its first line only when the car connects.
        XCTAssertNoThrow(try Data().write(to: zimmerRecord))
        zimmer.launchEnvironment["ZIMMER_CARPLAY_DRILL_RECORD"] = zimmerRecord.path
        launchApp(zimmer)
        openInTheCar()
        // Each kind of line is checked once, here and below: one that was never written would make
        // a tap Zimmer heard read as one it did not.
        XCTAssertTrue(whatZimmerDid().contains("drew the tiles"), "Zimmer records drawing the tiles: \(whatZimmerDid())")

        // Open: the two choices and the settings, and nothing else.
        XCTAssertTrue(waitFor(anyOf: Self.continueTitles, seconds: Int(timeout)), "Continue is offered: the fixture has a conversation open")
        XCTAssertTrue(waitFor(anyOf: Self.newTitles, seconds: Int(timeout)), "and New beside it")
        XCTAssertTrue(waitFor(anyOf: Self.settingsTitles, seconds: Int(timeout)), "and Voice settings, before any call")
        for gone in ["Needs you", "Running"] {
            XCTAssertFalse(car.buttons[gone].exists, "no \(gone) tab: the car is its two choices and the settings")
        }
        XCTAssertEqual(car.cells.count, 3, "three tiles on the screen; \(whatTheCarShowed)")
        photograph("carplay-home")
        record("the home", car.debugDescription)
        assertAlive("on the home screen")

        // Voice settings, before any call: the same panel as the call screen's gear, showing what
        // voice left behind, with Done as its way out because there is no call to go back to.
        // Only read here: the gear's visit below changes and resets them.
        tapTile(Self.settingsTitles[0], or: Self.settingsTitles[1], until: row("Done"))
        XCTAssertTrue(whatZimmerDid().contains("heard tile.settings"), "Zimmer records a tile's tap: \(whatZimmerDid())")
        XCTAssertTrue(whatZimmerDid().contains("drew the voice settings"), "and drawing the voice settings: \(whatZimmerDid())")
        XCTAssertFalse(row("Back to the call").exists, "no call to go back to")
        XCTAssertTrue(row("Reply length cap").waitForExistence(timeout: timeout), "the settings load; \(whatTheCarShowed)")
        XCTAssertTrue(anything(containing: "180").exists, "the cap a voice call set is the cap shown; \(whatTheCarShowed)")
        assertNoCallScreen("under the voice settings opened from the home", panelUp: true)
        photograph("carplay-voice-settings-from-home")
        record("the voice settings from the home", car.debugDescription)
        assertAlive("with the voice settings up from the home")
        tap(row("Done"), "Done", until: row("Reply length cap"), exists: false)
        XCTAssertTrue(whatZimmerDid().contains("heard row"), "Zimmer records a row's tap: \(whatZimmerDid())")
        XCTAssertTrue(waitFor(anyOf: Self.continueTitles, seconds: Int(timeout)), "and the tiles are back; \(whatTheCarShowed)")
        assertNoCallScreen("after the voice settings from the home: closing them calls nobody")
        photograph("carplay-home-after-settings")
        assertAlive("after the voice settings from the home")

        // Continue: one tap to the call screen, where the gear is, on a call held on Connecting….
        // The gear says the call screen is up, and the words cannot: the tile says Connecting…
        // while the tap finds its conversation, and on a stalled run that outlasts one look. The
        // screen also comes up wearing CarPlay's own Cancel. So the gear is the tap's answer, and
        // a tap Zimmer heard gets `hostStall` past `lostTap` for it: in
        // [run 48126264435, attempt 2](https://github.com/tadasant/zimmer/actions/runs/48126264435/attempts/2)
        // the host selected Continue at once, Zimmer heard it, and the host then went silent for
        // 35 seconds and drew the gear 52 seconds after the tap, past a 20-second wait for the gear alone.
        // In [run 52700937248, attempt 2](https://github.com/tadasant/zimmer/actions/runs/52700937248/attempts/2)
        // it was 65, with the host answering throughout.
        let gear = car.buttons["gearshape.fill"]
        // A tap that fails keeps the car's tree from `tap`'s own record of each unanswered tap.
        tapTile(Self.continueTitles[0], or: Self.continueTitles[1], until: gear)
        photograph("carplay-call-screen-gear")
        record("the call screen", car.debugDescription)
        XCTAssertTrue(text("Connecting…").waitForExistence(timeout: timeout), "the call is held on Connecting…; \(whatTheCarShowed)")

        // The car goes away with the call up, by the Simulator's own menu: the scene really
        // disconnects, and the phone goes to the call. The click can be made and the car stay
        // connected ([run 44560053511, attempt 1](https://github.com/tadasant/zimmer/actions/runs/44560053511/attempts/1):
        // no `carplay scene disconnected`, and the host silent from before the click until after
        // the test ended), whether the Simulator ignored it or the host stalled. So a phone still
        // off the call after `timeout` gets the click again, and the rest of `carGone` from the
        // first ask to land: the host's stall can hold up the disconnect, and the phone waits
        // `LiveHandover.settle` past it. The host itself is not asked: a query there can hang
        // XCUITest (limitations.md, "CarPlay's host can stop answering in the drill").
        let callOnThePhone = zimmer.descendants(matching: .any)["live.call.state"].firstMatch
        let landBy = Date().addingTimeInterval(Self.carGone)
        plug("Disabled")
        var landed = callOnThePhone.waitForExistence(timeout: timeout)
        var unplugs = 1
        if !landed {
            unplugs = 2
            record("the phone before the second unplug", zimmer.debugDescription)
            plug("Disabled")
            landed = callOnThePhone.waitForExistence(timeout: max(0, landBy.timeIntervalSinceNow))
        }
        photographThePhone("carplay-phone-after-the-car-left")
        record("the phone after the car left", zimmer.debugDescription)
        XCTAssertTrue(landed, "the phone goes to the call (unplugged \(unplugs)x); it showed:\n\(zimmer.debugDescription)")
        assertAlive("with the car gone and the call on the phone")

        // The car comes back: the call goes up on it again, and the phone stays as it is.
        plug("CarPlay")
        openInTheCar(callIsUp: true)
        XCTAssertTrue(car.buttons["gearshape.fill"].waitForExistence(timeout: timeout), "the call goes back to the car; \(whatTheCarShowed)")
        // The fixture presses the gear on its own clock, counted from when the app hears this
        // call screen went up, about when the drill sees the gear; `panelStall` covers the
        // difference.
        let gearPressed = Date().addingTimeInterval(Self.fixtureGearDelay)
        photograph("carplay-call-screen-after-the-car-came-back")
        assertAlive("with the car back")

        // Send now, in its state: the fixture shows Hearing you on this call, which hears nobody,
        // a few seconds after it goes up, and runs Send now's closure off the main thread a few
        // seconds after that. With no speech it finds nothing to send, so the screen stays as it
        // is and Zimmer stays up. XCUITest cannot press it, as it cannot press Mute or End.
        let hearing = text("Hearing you").waitForExistence(timeout: timeout)
        photograph("carplay-call-screen-send-now")
        record("the call screen with Send now", car.debugDescription)
        // What CarPlay calls the button, which is what VoiceOver reads: the symbol's own words.
        record("the call screen's button labels", car.buttons.allElementsBoundByIndex.map(\.label).joined(separator: "\n"))
        XCTAssertTrue(hearing, "Send now's state goes up; \(whatTheCarShowed)")
        Thread.sleep(forTimeInterval: 7)
        assertAlive("after Send now's closure ran off the main thread")
        XCTAssertTrue(text("Hearing you").exists, "a Send now with nothing to send leaves the screen as it is; \(whatTheCarShowed)")

        // XCUITest finds the gear and computes no hit point for it, as for Mute and End, and a
        // click from the Mac at its place does not reach it either. So the fixture runs the
        // gear's own closure, off the main thread, 25 seconds after the call screen goes up. The
        // wait runs to `panelStall` past that press.
        let panelWait = max(0, gearPressed.timeIntervalSinceNow) + Self.panelStall
        XCTAssertTrue(waitWhileAlive(for: row("Back to the call"), timeout: panelWait, "while waiting for the gear to open the voice settings"), "the gear opens the voice settings; \(whatTheCarShowed)")
        assertNoCallScreen("under the voice settings: the microphone is closed with it", panelUp: true)
        assertAlive("with the voice settings up")

        // What voice left behind, the reply cap first. Under Semantic the threshold would go
        // nowhere, so there is no row for it.
        XCTAssertTrue(row("Reply length cap").waitForExistence(timeout: timeout), "the settings load; \(whatTheCarShowed)")
        XCTAssertTrue(anything(containing: "180").exists, "the cap a voice call set is the cap shown; \(whatTheCarShowed)")
        XCTAssertFalse(row("Speech threshold").exists, "no control that does nothing under Semantic")
        photograph("carplay-voice-settings")

        // Silence: the threshold is real there, so it appears, with the value voice left.
        press("Turn detection", until: row("Back to settings"))
        photograph("carplay-voice-settings-choices")
        press("Silence", until: row("Speech threshold"))
        XCTAssertTrue(anything(containing: "0.92").exists, "the value voice left; \(whatTheCarShowed)")
        photograph("carplay-voice-settings-silence")

        // Reset to defaults: no cap, back on Semantic, and the threshold's row gone with it.
        press("Reset to defaults", until: anything(containing: "No cap (default)"))
        XCTAssertFalse(row("Speech threshold").exists, "and it is back on Semantic")
        photograph("carplay-voice-settings-reset")
        assertAlive("after the reset")

        // Back to the call: the same conversation is called again, and in this fixture that call
        // cannot connect (its Realtime secret points at realtime.invalid). The call screen goes
        // up, the call fails, and the car retries after 2, 5 and 15 seconds, each retry putting
        // the call screen up and taking it down — the churn that crashed it.
        press("Back to the call", until: car.descendants(matching: .any).matching(NSPredicate(format: "label == 'Connecting…' OR label CONTAINS 'etry'")).firstMatch)
        XCTAssertFalse(row("Reply length cap").exists, "the panel has left the stack")
        XCTAssertTrue(waitFor(anyOf: Self.retryingTitles, seconds: 30), "a failed call says it is retrying, on the tile")
        photograph("carplay-retrying")
        XCTAssertTrue(waitFor(anyOf: Self.retryTitles, seconds: 90), "and once the retries are spent, that Live Mode is unavailable")
        assertNoCallScreen("once the car has given up")
        XCTAssertTrue(waitFor(anyOf: Self.newTitles, seconds: Int(timeout)), "New stays beside Retry: the way out of a conversation that will not connect")
        XCTAssertEqual(car.cells.count, 3, "Retry, New and Voice settings; \(whatTheCarShowed)")
        photograph("carplay-unavailable")
        assertAlive("after three retries")

        // New: one tap to the call screen, on a conversation Zimmer has not answered yet (the fixture
        // holds the first for far longer than the look for the screen). One Connecting…, the call's, from the tap: there is no tile
        // saying it first while the conversation is made. In this fixture the call cannot connect
        // either. The hold outlasts `LiveRetry.budget`, so the car may give up without a retry.
        assertNoMicrophonePrompt("before New")
        tapTile(Self.newTitles[0], or: Self.newTitles[1])
        let newIsUp = car.buttons["gearshape.fill"].waitForExistence(timeout: timeout)
        photograph("carplay-new-connecting")
        record("New, before Zimmer has answered it", car.debugDescription)
        XCTAssertTrue(newIsUp, "New goes straight to the call screen; \(whatTheCarShowed)")
        XCTAssertTrue(waitFor(anyOf: Self.retryingTitles + Self.retryTitles, seconds: 90), "New tries a call")
        XCTAssertTrue(waitFor(anyOf: Self.retryTitles, seconds: 90), "and gives up on its own conversation")
        assertNoCallScreen("once New has given up")
        assertAlive("after New")

        // Nothing to continue: the conversation ends on the phone, behind the car's tiles, and
        // Retry finds nothing open. The car starts nothing in its place: one Live tile, New, and
        // the settings beside it.
        endTheConversationOnThePhone()
        tapTile(Self.retryTitles[1], or: Self.retryTitles[0])
        waitForTwoTiles()
        XCTAssertTrue(waitFor(anyOf: Self.newTitles, seconds: Int(timeout)), "with nothing open, New is what is left")
        XCTAssertFalse(Self.continueTitles.contains { text($0).exists }, "nothing to continue; \(whatTheCarShowed)")
        assertNoCallScreen("with nothing to continue")
        photograph("carplay-home-nothing-to-continue")
        assertAlive("with nothing to continue")

        // And New from there is one tap too, and retries like the rest.
        assertNoMicrophonePrompt("before New from the one tile")
        tapTile(Self.newTitles[0], or: Self.newTitles[1])
        XCTAssertTrue(waitFor(anyOf: Self.retryingTitles, seconds: 30), "New from the one tile tries a call")
        assertAlive("at the end of the drill")
    }

    // MARK: - Getting there

    /// Zimmer's CarPlay scene, from the CarPlay home screen: its icon, with Home pressed only while
    /// the icon is not up. `callIsUp`: the scene opens on the call, not the tiles.
    ///
    /// Nothing asks CarPlay's host (`car`) before the icon is tapped: only the dashboard. Just after
    /// the car is plugged back in, the host can stop answering XCUITest, and a query there fails
    /// the drill with `Failed to get matching snapshots` once its three 30-second tries run out.
    /// A look there first would find nothing anyway: the scene comes up from the icon, at launch
    /// and after the plug.
    ///
    /// The icon is tapped only if it is still there `iconSettles` after it was found: found is
    /// not the same as still there. In
    /// [run 48184539800, attempt 1](https://github.com/tadasant/zimmer/actions/runs/48184539800/attempts/1),
    /// at launch, the drill's press of Home waited 7.7 seconds for the dashboard to idle, and a
    /// single look took 3.8 seconds to find the icon. Half a second later the tap's own three tries
    /// found nothing: the grid had left the tree, and its windows were empty, with no label in
    /// them. An icon that leaves in its settling time is photographed and its replacement
    /// recorded, and the drill looks again. Home is pressed only while the icon is not up. It
    /// switches between the app grid and the Dashboard (identifier `CARStatusBarHomeButton`,
    /// label `CarStatusBarDashboardHomeButton`), so a press over the grid can take the icon away.
    /// An icon in the dashboard's tree is taken to be on screen: the run above's tree, with the
    /// grid gone, kept no hidden copy of it.
    private func openInTheCar(callIsUp: Bool = false) {
        let home = dashboard.descendants(matching: .any)["CARStatusBarHomeButton"]
        let icon = dashboard.descendants(matching: .any).matching(NSPredicate(format: "label == 'Zimmer'")).firstMatch
        var looks = 0
        var presses = 0
        var settled = false
        // Two presses of Home show both the grid and the Dashboard, from wherever the car was, and
        // a third covers one the host dropped. Five looks: one before and after each press, or
        // fewer presses and room for an icon that leaves.
        while !settled, looks < 5 {
            looks += 1
            // The first look is short: the car may be on the Dashboard or in another app, where
            // Home is the way to the icon. After a press, or a grid that left, the full timeout.
            if icon.waitForExistence(timeout: looks == 1 ? 5 : timeout) {
                settled = !waitForDisappearance(icon, timeout: Self.iconSettles)
                if !settled {
                    photograph("carplay-dashboard-icon-left-\(looks)")
                    record("the dashboard after Zimmer's icon left (look \(looks))", dashboard.debugDescription)
                }
                continue
            }
            guard presses < 3 else { break }
            if home.waitForExistence(timeout: 5) {
                home.tap()
                presses += 1
            }
        }
        XCTAssertTrue(settled, "Zimmer's icon stays up on the CarPlay home screen (\(looks) looks, Home pressed \(presses)x); it showed:\n\(dashboard.debugDescription)")
        tapTheIcon(icon)
        guard !callIsUp else { return }
        XCTAssertTrue(waitFor(anyOf: Self.newTitles, seconds: Int(timeout)), "Zimmer's CarPlay scene connected; \(whatTheCarShowed)")
    }

    /// Taps Zimmer's icon until the car's scene connects, at most three times. The scene connects
    /// at the tap, at launch and after the plug, so with no new `the car connected` in Zimmer's
    /// record the tap is taken to be lost, and only then is it made again. The record cannot tell a
    /// lost tap from a Zimmer too stalled to run its connect: a connect that comes, but later than
    /// `connectStall` after the tap, fails the drill, and one that is late but inside it leaves a record.
    ///
    /// In [run 50988224580, attempt 1](https://github.com/tadasant/zimmer/actions/runs/50988224580/attempts/1)
    /// XCUITest spent 76 seconds in its check for interrupting elements before it sent the tap,
    /// where it takes about one. The scene never connected, CarPlay's host logged nothing, and the
    /// icon was still on the CarPlay home screen when the drill failed 106 seconds later.
    private func tapTheIcon(_ icon: XCUIElement) {
        let before = connects()
        for number in 1...3 {
            icon.tap()
            let tapped = Date()
            if connected(since: before, within: Self.lostTap) { return }
            askForSamples()
            assertAlive("after a tap on Zimmer's icon")
            // Each waits out a stall on its side, as in `tap`, so a connect that is only late is
            // seen before the next tap.
            _ = dashboard.windows.firstMatch.exists
            _ = zimmer.windows.firstMatch.exists
            photograph("carplay-icon-tap-\(number)-unanswered")
            record("tap \(number) on Zimmer's icon: no connect in \(Int(Self.lostTap)) seconds", dashboard.debugDescription)
            if connected(since: before, within: 5) {
                let took = Int(Date().timeIntervalSince(tapped))
                record("tap \(number) on Zimmer's icon: a late connect", "seen \(took) seconds after the tap")
                XCTAssertLessThan(TimeInterval(took), Self.connectStall, "Zimmer's CarPlay scene connected too long after the tap on its icon")
                return
            }
        }
        XCTFail("three taps on Zimmer's icon never connected its CarPlay scene; the CarPlay home screen showed:\n\(dashboard.debugDescription)")
    }

    /// How many times the car's scene has connected to Zimmer.
    private func connects() -> Int { whatZimmerDid().filter { $0 == "the car connected" }.count }

    private func connected(since count: Int, within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if connects() > count { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return connects() > count
    }

    /// Clicks an item of the Simulator's External Displays menu, through `ios/bin/ui-test`: only
    /// the Mac can reach it. It removes the file once it has clicked.
    private func plug(_ item: String) {
        let directory = ProcessInfo.processInfo.environment["ZIMMER_UI_TEST_ARTIFACTS"] ?? ""
        let file = URL(fileURLWithPath: directory).appendingPathComponent("carplay-plug")
        XCTAssertNoThrow(try Data(item.utf8).write(to: file))
        for _ in 0..<60 where FileManager.default.fileExists(atPath: file.path) {
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "ios/bin/ui-test did not click \(item)")
    }

    /// End the open conversation from the phone's own Live screen, in this same process. The
    /// fixture lands there with voice on and starts no call.
    private func endTheConversationOnThePhone() {
        // The phone is on a Live thread: the one it landed on when the car left, which New ended,
        // or, once that thread has seen it end, the one New made. New ends the old conversation
        // only when Zimmer answers it, at the end of the fixture's hold, so this Back can land just
        // as the thread follows. Back out to the list, and in again to the one that is open.
        let thread = zimmer.navigationBars["Live Mode"]
        if thread.waitForExistence(timeout: 3) {
            backToTheList(from: thread)
            zimmer.buttons["live.done"].tap()
        }
        let open = zimmer.buttons["live.open"]
        XCTAssertTrue(open.waitForExistence(timeout: timeout), "the waveform button is on the phone's session list")
        open.tap()
        let menu = zimmer.buttons["live.conversation.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: timeout), "the waveform button lands in the open conversation")
        menu.tap()
        let end = zimmer.buttons["End conversation"]
        XCTAssertTrue(end.waitForExistence(timeout: timeout), "the menu offers End conversation")
        end.tap()
        XCTAssertTrue(waitForDisappearance(menu), "the conversation ended on the phone")
    }

    /// Back from a Live thread to Live's list, made again only when Zimmer's record says Live's
    /// screen never went to the list since the first Back (`live path … -> []`).
    ///
    /// In [run 48184539800, attempt 2](https://github.com/tadasant/zimmer/actions/runs/48184539800/attempts/2)
    /// the thread followed New's conversation about two seconds before the Back, and the Back left
    /// no mark: the screen recording shows no pop from the tap to the failure 22 seconds later,
    /// and the tree XCUITest read for the tap was still the thread that had been replaced. The app
    /// replaces a thread in place, with no push for a Back to land in; this is for a Back the
    /// app never hears. A Back that did reach the list and was covered again is the app's
    /// bug, and fails with the path's moves as the evidence.
    private func backToTheList(from thread: XCUIElement) {
        let done = zimmer.buttons["live.done"]
        let before = whatLiveDid().count
        for number in 1...3 {
            // A Back that worked before the app wrote its line has no bar left to tap.
            guard number == 1 || thread.exists else {
                XCTAssertTrue(done.waitForExistence(timeout: timeout), "Back leads to the Live list; the phone showed:\n\(zimmer.debugDescription)")
                return
            }
            thread.buttons["BackButton"].tap()
            if done.waitForExistence(timeout: Self.lostTap) { return }
            let moves = Array(whatLiveDid().dropFirst(before))
            record("Back \(number): no list in \(Int(Self.lostTap)) seconds",
                   (moves.isEmpty ? "Live's screen did not move" : moves.joined(separator: "\n")) + "\n\n" + zimmer.debugDescription)
            guard !moves.contains(where: { $0.hasSuffix("-> []") }) else {
                XCTAssertTrue(done.waitForExistence(timeout: timeout), "Back leads to the Live list, and stays there (\(moves.joined(separator: ", "))); the phone showed:\n\(zimmer.debugDescription)")
                return
            }
        }
        XCTFail("three Backs never took Live's screen to the list (\(Array(whatLiveDid().dropFirst(before)).joined(separator: ", "))); the phone showed:\n\(zimmer.debugDescription)")
    }

    /// The tile's words, longest first: CarPlay chooses among them by the width it has.
    private static let continueTitles = ["Continue conversation", "Continue"]
    private static let newTitles = ["New conversation", "New"]
    private static let retryingTitles = ["Live Mode unavailable, retrying…", "Retrying…"]
    private static let retryTitles = ["Live Mode unavailable. Tap to retry", "Retry"]
    private static let settingsTitles = ["Voice settings", "Settings"]

    /// Any element with these words: the tile's text, or the call screen's title.
    private func text(_ label: String) -> XCUIElement {
        car.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// A list row by its title: the cell has no label of its own, its title and detail do. The
    /// list is a table; the grid's tile is a cell too, in a collection view, and during a call it
    /// says Back to the call.
    private func row(_ words: String) -> XCUIElement {
        car.tables.cells.containing(NSPredicate(format: "label BEGINSWITH %@", words)).firstMatch
    }

    /// Tap a list row, and wait for `shown`.
    private func press(_ words: String, until shown: XCUIElement) {
        let target = row(words)
        XCTAssertTrue(target.waitForExistence(timeout: timeout), "no \(words) row; \(whatTheCarShowed)")
        tap(target, words, until: shown)
    }

    private func anything(containing words: String) -> XCUIElement {
        car.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
    }

    /// What XCUITest could see, kept with the run.
    private func record(_ name: String, _ tree: String) {
        let attachment = XCTAttachment(string: tree)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Taps the tile with either of its titles (CarPlay draws one or the other, by the width it
    /// has) until `shown` is up, or with no `shown`, until the tile has left the screen: Continue,
    /// New and Retry each leave it as soon as Zimmer takes the tap (`CarPlayLive.start`).
    private func tapTile(_ label: String, or other: String, until shown: XCUIElement? = nil) {
        // A grid tile is a button named for its symbol with the tile's words as a text inside.
        let tile = car.buttons.containing(NSPredicate(format: "label IN %@", [label, other])).firstMatch
        guard tile.waitForExistence(timeout: timeout) else {
            XCTFail("no \(label) tile; \(whatTheCarShowed)")
            return
        }
        tap(tile, "the \(label) tile", until: shown ?? tile, exists: shown != nil)
    }

    /// Taps `target` until `sign` is up (or gone, with `exists` false), at most three times.
    ///
    /// CarPlay's host can drop a synthesized tap: in
    /// [run 44225446120](https://github.com/tadasant/zimmer/actions/runs/44225446120) on New and
    /// [run 45551203903, attempt 1](https://github.com/tadasant/zimmer/actions/runs/45551203903/attempts/1)
    /// on Voice settings, its window got the touch down and up and it never logged its
    /// `button selected`, so Zimmer's handler never ran. Only a tap like that is made again:
    /// `CarPlayDrillRecord` must say Zimmer has run no handler and drawn nothing since the first
    /// one. A tap Zimmer heard, or one on a screen Zimmer redrew under it, is Zimmer's to answer,
    /// and the drill fails when it does not within `hostStall`.
    private func tap(_ target: XCUIElement, _ name: String, until sign: XCUIElement, exists: Bool = true) {
        func answered(within seconds: TimeInterval) -> Bool {
            if exists { return sign.waitForExistence(timeout: seconds) }
            return waitForDisappearance(sign, timeout: seconds)
        }
        // Counted from the first tap: a line that comes late is still an answer to one of them.
        let before = whatZimmerDid().count
        for number in 1...3 {
            target.tap()
            let tapped = Date()
            if answered(within: Self.lostTap) { return }
            askForSamples()
            assertAlive("after a tap on \(name)")
            // A host or an app that has stalled may not have heard the tap yet, and a second one
            // would land on whatever the first brings up (run 45543521487, attempt 1). Each of
            // these waits out a stall on its side.
            _ = car.windows.firstMatch.exists
            _ = zimmer.windows.firstMatch.exists
            record("tap \(number) on \(name): no answer in \(Int(Self.lostTap)) seconds", car.debugDescription)
            if sign.exists == exists { return }
            // Last, so that as little as possible comes between this look and the next tap.
            let did = whatZimmerDid(since: before, within: 5)
            record("tap \(number) on \(name): what Zimmer did", did.isEmpty ? "nothing" : did.joined(separator: "\n"))
            guard did.isEmpty else {
                XCTAssertTrue(answered(within: Self.hostStall), "tapping \(name) did nothing, and Zimmer had its chance (\(did.joined(separator: ", "))); \(whatTheCarShowed)")
                record("tap \(number) on \(name): a late answer", "seen \(Int(Date().timeIntervalSince(tapped))) seconds after the tap")
                return
            }
        }
        XCTFail("three taps on \(name) never reached Zimmer; \(whatTheCarShowed)")
    }

    /// Has `ios/bin/ui-test` sample Zimmer and CarPlay's host, for what each is doing while a tap goes
    /// unanswered, and leaves Zimmer alone for 2 seconds so that they can start: a question from the
    /// drill could be what wakes it.
    private func askForSamples() {
        try? Data().write(to: zimmerRecord.deletingLastPathComponent().appendingPathComponent("carplay-stalled"))
        Thread.sleep(forTimeInterval: 2)
    }

    /// The file Zimmer keeps `CarPlayDrillRecord` in, which the run keeps too.
    private let zimmerRecord = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ZIMMER_UI_TEST_ARTIFACTS"] ?? "")
        .appendingPathComponent("carplay-drill-record.txt")

    /// What Zimmer has done in the car so far, oldest first. A record that cannot be read fails the
    /// drill, because it would read as a Zimmer that heard nothing.
    /// The phone's Live screen moving (`live path …`) is not the car's, and is left out.
    private func whatZimmerDid() -> [String] {
        theRecord().filter { !$0.hasPrefix(Self.livePath) }
    }

    /// Every move of the phone's Live screen so far, oldest first: `live path [old] -> [new]`, by
    /// conversation id, `[]` for the list.
    private func whatLiveDid() -> [String] {
        theRecord().filter { $0.hasPrefix(Self.livePath) }
    }

    private static let livePath = "live path "

    private func theRecord() -> [String] {
        guard let text = try? String(contentsOf: zimmerRecord, encoding: .utf8) else {
            XCTFail("Zimmer keeps no record for the drill at \(zimmerRecord.path)")
            return []
        }
        return text.split(separator: "\n").map(String.init)
    }

    /// What Zimmer has done since it had done `count` things, waiting for the first of it.
    private func whatZimmerDid(since count: Int, within seconds: Int) -> [String] {
        for _ in 0..<seconds {
            let did = Array(whatZimmerDid().dropFirst(count))
            if !did.isEmpty { return did }
            Thread.sleep(forTimeInterval: 1)
        }
        return Array(whatZimmerDid().dropFirst(count))
    }

    /// The home comes down to New and Voice settings, checking Zimmer is alive each second.
    private func waitForTwoTiles() {
        for _ in 0..<Int(timeout) {
            if car.cells.count == 2 { return }
            assertAlive("while waiting for two tiles")
            Thread.sleep(forTimeInterval: 1)
        }
        XCTFail("still \(car.cells.count) tiles; \(whatTheCarShowed)")
    }

    /// Polls rather than one `waitForExistence`, checking Zimmer is alive each second, so a
    /// crash fails the drill when it happens rather than when the wait runs out.
    private func waitFor(anyOf labels: [String], seconds: Int) -> Bool {
        for _ in 0..<seconds {
            if labels.contains(where: { text($0).exists }) { return true }
            assertAlive("while waiting for \(labels.joined(separator: " or "))")
            Thread.sleep(forTimeInterval: 1)
        }
        return labels.contains(where: { text($0).exists })
    }

    /// One long wait that a crash ends when it happens, rather than when the wait runs out.
    private func waitWhileAlive(for element: XCUIElement, timeout: TimeInterval, _ when: String) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.waitForExistence(timeout: 2) { return true }
            assertAlive(when)
            // Each look is a question the car's host has to answer. Both times it held the panel
            // past the wait, it drew it 7 to 16 seconds after the questions stopped, so this leaves
            // it alone between looks, in case they are what holds it up.
            Thread.sleep(forTimeInterval: 3)
        }
        return element.exists
    }

    /// The call screen's title is one of its five states. With no call it must be gone: a call
    /// screen left up over a car that gave up is the bug this drill first caught (CarPlay hands
    /// back a stand-in for the template it presented, so a dismissal that compared by identity
    /// never happened).
    ///
    /// With the voice settings up, *Listening* is one of their rows, so it says nothing there.
    private func assertNoCallScreen(_ when: String, panelUp: Bool = false) {
        var titles = ["Connecting…", "Hearing you", "Replying", "Muted"]
        if !panelUp { titles.append("Listening") }
        let title = car.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", titles)).firstMatch
        XCTAssertTrue(waitForDisappearance(title, timeout: 10),
                      "the call screen is still up \(when); \(whatTheCarShowed)")
    }

    /// No system alert over the phone. XCUITest answers one Don't Allow when a tap finds it up,
    /// and a refused microphone makes the car give up at once instead of retrying.
    private func assertNoMicrophonePrompt(_ when: String) {
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        XCTAssertFalse(alert.exists, "a system alert is up \(when); it showed:\n\(alert.debugDescription)")
    }

    private var isAlive: Bool { zimmer.state == .runningForeground || zimmer.state == .runningBackground }

    private func assertAlive(_ when: String) {
        XCTAssertTrue(isAlive,
                      "Zimmer is not running \(when): it crashed (state \(zimmer.state.rawValue))")
    }

    /// For a failure message: the car's tree, after whether Zimmer is there to draw it. With
    /// Zimmer dead the tree is empty, and on its own reads as a car that drew nothing
    /// ([run 45103157432](https://github.com/tadasant/zimmer/actions/runs/45103157432)).
    private var whatTheCarShowed: String {
        guard isAlive else {
            let why = zimmer.state == .notRunning ? "it died, and any crash report is printed after the tests" : "not a state it can draw the car from"
            return "Zimmer is NOT RUNNING (state \(zimmer.state.rawValue)): \(why). The car, with no app behind it, showed:\n\(car.debugDescription)"
        }
        return "the car showed:\n\(car.debugDescription)"
    }

    /// The phone's own screen, kept with the run.
    private func photographThePhone(_ name: String) {
        attachScreenshot(XCUIScreen.screens[0], named: name)
    }

    /// The CarPlay window, kept with the run.
    private func photograph(_ name: String) {
        guard XCUIScreen.screens.count > 1 else { return }
        attachScreenshot(XCUIScreen.screens[1], named: name)
    }
}
