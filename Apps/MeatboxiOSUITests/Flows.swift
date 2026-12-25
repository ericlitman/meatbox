import XCTest

@MainActor
final class Flows: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testAnswerCard() throws {
        try pair()
        let card = element(containing: "Which interval should the availability report use?")
        require(card, within: 60, "The seeded question did not reach the inbox")
        card.tap()
        let daily = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Daily'")).firstMatch
        require(daily, "The card did not open")
        attachScreenshot("card")
        daily.tap()
        let send = app.buttons["Send"]
        require(send, "The card has no Send button")
        send.tap()
        let receipt = element(containing: "Your answer")
        if !receipt.waitForExistence(timeout: 5) {
            require(card, "The answered card is not in the inbox")
            card.tap()
        }
        require(receipt, "The receipt did not open")
        require(app.staticTexts["Daily"], "The receipt does not show Daily")
        attachScreenshot("receipt")
    }

    private func pair() throws {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["MEATBOX_PAIR_URI"])
        try app.open(XCTUnwrap(URL(string: link)))
        dismissAlerts()
        for title in ["Continue", "Connect"] {
            let button = app.buttons[title].firstMatch
            require(button, "Pairing has no \(title) button")
            button.tap()
        }
        let saved = app.buttons["Open Meatbox"]
        let unsaved = element(containing: "Couldn’t save this account")
        let ended = NSPredicate { _, _ in saved.exists || unsaved.exists }
        wait(for: [XCTNSPredicateExpectation(predicate: ended, object: nil)], timeout: 30)
        if unsaved.exists {
            attachScreenshot("pairing")
            XCTFail("Pairing did not save the account on this phone (keychain group)")
        }
        saved.tap()
        dismissAlerts()
    }

    private func dismissAlerts() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let accept = springboard.buttons
            .matching(NSPredicate(format: "label IN {'Allow', 'Open', 'OK'}")).firstMatch
        while accept.waitForExistence(timeout: 3) {
            accept.tap()
        }
    }

    private func element(containing text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func require(
        _ element: XCUIElement, within seconds: TimeInterval = 20, _ problem: String
    ) {
        guard !element.waitForExistence(timeout: seconds) else { return }
        attachScreenshot("failure")
        XCTFail(problem)
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
