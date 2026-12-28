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
        openSeededCardAndSelectDaily()
        let send = app.buttons["Send"]
        require(send, "The card has no Send button")
        send.tap()
        requireReceiptWithDaily()
    }

    func testSendLeft() throws {
        try sendWithKeyboardOpen(tappingAt: 0.08)
    }

    func testSendMiddle() throws {
        try sendWithKeyboardOpen(tappingAt: 0.5) { note in
            let hide = app.buttons["Hide keyboard"]
            require(hide, "The keyboard is open without a Hide keyboard button")
            hide.tap()
            XCTAssertTrue(
                app.keyboards.firstMatch.waitForNonExistence(timeout: 5),
                "Hide keyboard did not close the keyboard"
            )
            attachScreenshot("keyboard-hidden")
            XCTAssertTrue(app.buttons["Send"].exists, "Hide keyboard sent the answer")
            XCTAssertEqual(note.value as? String, "synthetic note")
            focus(note)
        }
    }

    func testSendRight() throws {
        try sendWithKeyboardOpen(tappingAt: 0.92)
    }

    private func sendWithKeyboardOpen(
        tappingAt position: Double, afterTyping: (XCUIElement) -> Void = { _ in }
    ) throws {
        try pair()
        openSeededCardAndSelectDaily()
        let note = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Note, '")).firstMatch
        for _ in 0 ..< 5 where !note.isHittable {
            app.swipeUp()
        }
        focus(note)
        note.typeText("synthetic note")
        afterTyping(note)
        let send = app.buttons["Send"]
        attachScreenshot("keyboard")
        let keyboard = app.keyboards.firstMatch.frame
        XCTAssertFalse(note.frame.intersects(send.frame), "Send covers the note")
        XCTAssertFalse(note.frame.intersects(keyboard), "The keyboard covers the note")
        XCTAssertFalse(send.frame.intersects(keyboard), "The keyboard covers Send")
        send.coordinate(withNormalizedOffset: CGVector(dx: position, dy: 0.5)).tap()
        let sent = send.waitForNonExistence(timeout: 5)
        if !sent {
            attachScreenshot("failure")
        }
        XCTAssertTrue(sent, "One tap on Send with the keyboard open did not send the answer")
        requireReceiptWithDaily()
    }

    private func focus(_ note: XCUIElement) {
        note.tap()
        require(app.keyboards.firstMatch, "The software keyboard did not open")
    }

    private var seededCard: XCUIElement {
        element(containing: "Which interval should the availability report use?")
    }

    private func openSeededCardAndSelectDaily() {
        require(seededCard, within: 60, "The seeded question did not reach the inbox")
        seededCard.tap()
        let daily = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Daily'")).firstMatch
        require(daily, "The card did not open")
        attachScreenshot("card")
        daily.tap()
    }

    private func requireReceiptWithDaily() {
        let receipt = element(containing: "Your answer")
        if !receipt.waitForExistence(timeout: 5) {
            require(seededCard, "The answered card is not in the inbox")
            seededCard.tap()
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
