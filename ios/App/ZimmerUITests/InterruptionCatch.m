#import "ZimmerUITests-Bridging-Header.h"

static void ZimmerCatchingInterruption(void (NS_NOESCAPE ^action)(void)) {
    @try {
        action();
    } @catch (NSException *exception) {
        // XCTest's own `_XCTestCaseInterruptionException`, thrown after it has recorded the failure.
        if (![NSStringFromClass([exception class]) containsString:@"Interruption"]) { @throw; }
    }
}

XCUIScreenshot *_Nullable ZimmerScreenshot(id<XCUIScreenshotProviding> source) {
    __block XCUIScreenshot *shot = nil;
    ZimmerCatchingInterruption(^{ shot = [source screenshot]; });
    return shot;
}

void ZimmerLaunch(XCUIApplication *app) {
    ZimmerCatchingInterruption(^{ [app launch]; });
}

void ZimmerPress(XCUIElement *element, NSTimeInterval duration) {
    ZimmerCatchingInterruption(^{ [element pressForDuration:duration]; });
}

void ZimmerDrag(XCUICoordinate *from, XCUICoordinate *to, NSTimeInterval press, NSTimeInterval hold) {
    ZimmerCatchingInterruption(^{
        [from pressForDuration:press thenDragToCoordinate:to withVelocity:XCUIGestureVelocityDefault thenHoldForDuration:hold];
    });
}
