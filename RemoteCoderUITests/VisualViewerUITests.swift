import XCTest

final class VisualViewerUITests: XCTestCase {
    @MainActor
    func testClosesWithTheButtonAndADragOnlyFromThePageTop() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-visual-object-preview", "visualRows", "-taskCompletionNotificationsEnabled", "NO"]
        app.launch()

        let earlier = app.buttons["Trip plan · earlier version"]
        XCTAssertTrue(earlier.waitForExistence(timeout: 20))
        earlier.tap()
        let close = app.buttons["visual-viewer-close"]
        let title = app.webViews.staticTexts["Copenhagen weekend"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(title.waitForExistence(timeout: 20))
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))

        earlier.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 20))
        let page = app.webViews.firstMatch
        let top = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 400)))
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(earlier.isHittable)

        earlier.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 20))
        page.swipeUp()
        let scrolled = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        scrolled.press(forDuration: 0.05, thenDragTo: scrolled.withOffset(CGVector(dx: 0, dy: 120)))
        XCTAssertTrue(close.waitForExistence(timeout: 2))
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
    }
}
