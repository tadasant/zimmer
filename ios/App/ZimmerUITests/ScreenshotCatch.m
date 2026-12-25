#import "ZimmerUITests-Bridging-Header.h"

XCUIScreenshot *_Nullable ZimmerScreenshot(id<XCUIScreenshotProviding> source) {
    @try {
        return [source screenshot];
    } @catch (NSException *exception) {
        // XCTest's own `_XCTestCaseInterruptionException`, thrown after it has recorded the failure.
        if ([NSStringFromClass([exception class]) containsString:@"Interruption"]) { return nil; }
        @throw;
    }
}
