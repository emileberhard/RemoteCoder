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
        page.swipeDown(velocity: .fast)
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(earlier.isHittable)

        earlier.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 20))
        let resting = title.frame.minY
        page.swipeUp()
        page.swipeUp()
        XCTAssertLessThan(title.frame.minY, resting - page.frame.height / 2)
        page.swipeDown(velocity: .fast)
        XCTAssertFalse(close.waitForNonExistence(timeout: 2))
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
    }
}
