#import <XCTest/XCTest.h>

NS_ASSUME_NONNULL_BEGIN

/// `source.screenshot`, or nil when XCTest ended the call by throwing.
///
/// `screenshot` cannot return nothing, so when it fails XCTest records the failure and then
/// throws, whatever `continueAfterFailure` says, and the throw ends the test. With the failure
/// expected, the test would stop there and pass, with every assertion after the picture unrun
/// (actions/runs/51707333810). Swift cannot catch it, so this does. Any other exception goes on.
XCUIScreenshot *_Nullable ZimmerScreenshot(id<XCUIScreenshotProviding> source);

NS_ASSUME_NONNULL_END
