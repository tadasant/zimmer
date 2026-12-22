import XCTest

extension XCTestCase {
    /// Taps Settings on the More tab until its sheet is up. The tests that start from there go
    /// through here rather than tapping once.
    ///
    /// The tap can be lost. On main's run 51056430832 (photos shard), in the first test after the
    /// boot, XCUITest sent the tap to the middle of the row and had it confirmed, and 20 seconds
    /// later the app was still on More with no sheet, so the test blamed `/me`, which nothing had
    /// asked for. A person taps again; so does this, but only while there is no sheet and the row
    /// can still be tapped. The row only opens the sheet. A sheet that starts to rise between that
    /// look and the tap takes the tap itself, where the row was. Each retry keeps the app's
    /// hierarchy as an attachment, on green runs too, so how often a tap is lost stays visible. The
    /// first two tries wait 5 seconds and the last the whole `timeout`, and a sheet that never
    /// opens fails the test.
    @MainActor
    func openSettingsFromMore(_ app: XCUIApplication, timeout: TimeInterval = 20,
                              file: StaticString = #filePath, line: UInt = #line) {
        let row = app.buttons["more.settings"]
        XCTAssertTrue(row.waitForExistence(timeout: timeout), "the More tab offers Settings", file: file, line: line)
        let sheet = app.navigationBars["Settings"]
        let attempts = 3
        for attempt in 1...attempts {
            if attempt == 1 {
                row.tap()
            } else {
                // Kept first: it walks the whole tree, and the look before the tap must be the last.
                let still = XCTAttachment(string: app.debugDescription)
                still.name = "Settings was not open after tap \(attempt - 1)"
                still.lifetime = .keepAlways
                add(still)
                if !sheet.exists, row.exists, row.isHittable { row.tap() }
            }
            if sheet.waitForExistence(timeout: attempt == attempts ? timeout : 5) { return }
        }
        XCTFail("Settings did not open after \(attempts) tries", file: file, line: line)
    }
}
