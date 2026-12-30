import XCTest

private struct Card {
    let question: String
    let choice: String

    static let interval = Card(
        question: "Which interval should the availability report use?", choice: "Daily"
    )
    static let pictures = Card(question: "Use the daily chart on phones?", choice: "Use daily")
}

@MainActor
final class Flows: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testAnswerCard() throws {
        try pair()
        openAndChoose(.interval)
        let send = app.buttons["Send"]
        require(send, "The card has no Send button")
        send.tap()
        requireReceipt(.interval)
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

    func testLongNote() throws {
        let note = try openNote(on: .interval)
        typeEightLines(in: note)
        tapSend(on: .interval)
    }

    func testLongNoteMiddle() throws {
        let note = try openNote(on: .interval)
        typeEightLines(in: note)
        let send = app.buttons["Send"]
        note.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 2.5 / 8)).tap()
        let top = app.buttons["Talk it through"].frame.maxY
        for _ in 0 ..< 5 where note.frame.centerOfLine(3, of: 8) < send.frame.minY {
            dragCard(from: top + 30, to: send.frame.minY - 20)
        }
        attachScreenshot("line-three-hidden")
        let scrolled = note.frame
        XCTAssertGreaterThan(
            scrolled.centerOfLine(3, of: 8), send.frame.minY, "Line three is not behind Send"
        )
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(note.frame, scrolled, "The card moved after a scroll by hand")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "The scroll closed the keyboard")
        app.typeText("\nline added")
        attachScreenshot("line-added")
        let added = note.frame.centerOfLine(4, of: 9)
        XCTAssertGreaterThan(added, top, "The added line is above the card")
        XCTAssertLessThan(added, send.frame.minY, "The added line is behind Send")
        tapSend(on: .interval)
    }

    func testLongNotePictures() throws {
        let note = try openNote(on: .pictures)
        typeEightLines(in: note)
        tapSend(on: .pictures)
    }

    func testBackgroundDraft() throws {
        let note = try openNote(on: .interval)
        note.typeText("background draft note")
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        XCTAssertFalse(
            app.staticTexts["Shared storage unavailable"].exists,
            "Shared storage became unavailable after backgrounding"
        )
        XCTAssertFalse(
            app.alerts.firstMatch.exists,
            "An unexpected alert appeared after returning from background"
        )
        let restored = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Note, '")).firstMatch
        require(restored, "The draft note field disappeared after returning from background")
        XCTAssertEqual(restored.value as? String, "background draft note")
        attachScreenshot("after-reopen")
        focus(restored)
        app.typeText("\nforeground edit")
        Thread.sleep(forTimeInterval: 2)
        attachScreenshot("after-foreground-edit")
        XCTAssertEqual(restored.value as? String, "background draft note\nforeground edit")
    }

    private func typeEightLines(in note: XCUIElement) {
        let send = app.buttons["Send"]
        let numbers = ["one", "two", "three", "four", "five", "six", "seven", "eight"]
        for (index, number) in numbers.enumerated() {
            app.typeText(index == 0 ? "line \(number)" : "\nline \(number)")
            let visible = note.frame.maxY <= send.frame.minY
            if [0, 4, 7].contains(index) || !visible {
                attachScreenshot("line-\(number)")
            }
            XCTAssertTrue(app.keyboards.firstMatch.exists, "The keyboard closed at line \(number)")
            XCTAssertTrue(visible, "The note is behind Send at line \(number)")
        }
    }

    private func dragCard(from start: CGFloat, to end: CGFloat) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: 8, dy: start)).press(
            forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: 8, dy: end)),
            withVelocity: .slow, thenHoldForDuration: 0.5
        )
    }

    private func openNote(on card: Card) throws -> XCUIElement {
        try pair()
        openAndChoose(card)
        let note = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Note, '")).firstMatch
        scroll(to: note)
        focus(note)
        return note
    }

    private func scroll(to element: XCUIElement) {
        for _ in 0 ..< 5 where !element.isHittable {
            app.swipeUp()
        }
    }

    private func sendWithKeyboardOpen(
        tappingAt position: Double, afterTyping: (XCUIElement) -> Void = { _ in }
    ) throws {
        let note = try openNote(on: .interval)
        note.typeText("synthetic note")
        afterTyping(note)
        let send = app.buttons["Send"]
        attachScreenshot("keyboard")
        let keyboard = app.keyboards.firstMatch.frame
        XCTAssertFalse(note.frame.intersects(send.frame), "Send covers the note")
        XCTAssertFalse(note.frame.intersects(keyboard), "The keyboard covers the note")
        XCTAssertFalse(send.frame.intersects(keyboard), "The keyboard covers Send")
        tapSend(on: .interval, at: position)
    }

    private func tapSend(on card: Card, at position: Double = 0.5) {
        let send = app.buttons["Send"]
        send.coordinate(withNormalizedOffset: CGVector(dx: position, dy: 0.5)).tap()
        let sent = send.waitForNonExistence(timeout: 5)
        if !sent {
            attachScreenshot("failure")
        }
        XCTAssertTrue(sent, "One tap on Send with the keyboard open did not send the answer")
        requireReceipt(card)
    }

    private func focus(_ note: XCUIElement) {
        note.tap()
        require(app.keyboards.firstMatch, "The software keyboard did not open")
    }

    private func openAndChoose(_ card: Card) {
        let row = element(containing: card.question)
        require(row, within: 60, "The seeded question did not reach the inbox")
        row.tap()
        let choice = app.buttons
            .matching(NSPredicate(format: "label BEGINSWITH %@", card.choice)).firstMatch
        require(choice, "The card did not open")
        let enabled = NSPredicate(format: "enabled == true")
        wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: choice)], timeout: 30)
        attachScreenshot("card")
        scroll(to: choice)
        choice.tap()
    }

    private func requireReceipt(_ card: Card) {
        let receipt = element(containing: "Your answer")
        if !receipt.waitForExistence(timeout: 5) {
            let row = element(containing: card.question)
            require(row, "The answered card is not in the inbox")
            row.tap()
        }
        require(receipt, "The receipt did not open")
        require(app.staticTexts[card.choice], "The receipt does not show \(card.choice)")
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

private extension CGRect {
    func centerOfLine(_ line: CGFloat, of count: CGFloat) -> CGFloat {
        minY + height * (line - 0.5) / count
    }
}
