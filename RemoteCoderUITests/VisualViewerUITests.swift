import XCTest

final class VisualViewerUITests: XCTestCase {
    @MainActor
    func testOpensTheEarlierVersionAndDismissesWithADrag() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-visual-object-preview", "visualRows", "-taskCompletionNotificationsEnabled", "NO"]
        app.launch()

        let earlier = app.buttons["Trip plan · earlier version"]
        XCTAssertTrue(earlier.waitForExistence(timeout: 20))
        earlier.tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(app.webViews.staticTexts["Copenhagen weekend"].waitForExistence(timeout: 20))

        let start = close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 260)))
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(earlier.isHittable)
    }
}
