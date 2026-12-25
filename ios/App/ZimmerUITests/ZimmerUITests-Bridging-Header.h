#import <XCTest/XCTest.h>

NS_ASSUME_NONNULL_BEGIN

// XCUITest actions that return after they fail, for use under `absorbingFailure`.
//
// When an XCUITest action fails, XCTest records the failure and then throws, whatever
// `continueAfterFailure` says, and the throw ends the test. With the failure expected, the test
// stops there and passes, with every assertion after it unrun (actions/runs/51707333810 for a
// picture, 51715562271 for a press). Swift cannot catch it, so these do. Any other exception goes on.

/// `source.screenshot`, or nil when it failed.
XCUIScreenshot *_Nullable ZimmerScreenshot(id<XCUIScreenshotProviding> source);

/// `app.launch()`.
void ZimmerLaunch(XCUIApplication *app);

/// `element.press(forDuration:)`.
void ZimmerPress(XCUIElement *element, NSTimeInterval duration);

/// `from.press(forDuration:thenDragTo:withVelocity:thenHoldForDuration:)` at the default velocity.
void ZimmerDrag(XCUICoordinate *from, XCUICoordinate *to, NSTimeInterval press, NSTimeInterval hold);

NS_ASSUME_NONNULL_END
