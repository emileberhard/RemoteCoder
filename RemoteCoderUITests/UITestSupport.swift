import XCTest

@MainActor
extension XCTestCase {
    func launchRemoteCoder(_ arguments: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-skip-notification-authorization"] + arguments
        app.launch()
        return app
    }

    func launchDraft() -> XCUIApplication {
        continueAfterFailure = false
        let app = launchRemoteCoder()
        let newChat = app.buttons["New chat"]
        XCTAssertTrue(newChat.waitForExistence(timeout: 45))
        newChat.tap()
        return app
    }

    func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func captureScreen(name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func waitForEnabled(_ element: XCUIElement) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 30), .completed)
    }
}
