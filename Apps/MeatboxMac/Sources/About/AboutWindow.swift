import AppKit
import WebKit

@MainActor
final class AboutWindow: NSObject {
    private var window: NSWindow?
    private var room: AboutRoom?
    private var view: RoomView?
    private var closing: Task<Void, any Error>?

    var isKey: Bool {
        window?.isKeyWindow == true
    }

    func open() {
        if closing != nil {
            window?.close()
        }
        if window == nil {
            build()
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.performClose(nil)
    }

    private func build() {
        let window = RoomWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                                styleMask: [.titled, .closable, .fullSizeContentView],
                                backing: .buffered, defer: false)
        window.title = "About Meatbox"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        let configuration = AboutRoom.configuration()
        configuration.preferences.tabFocusesLinks = true
        let view = RoomView(frame: NSRect(x: 0, y: 0, width: 720, height: 480),
                            configuration: configuration)
        view.alphaValue = 0
        window.contentView = view
        window.center()
        let room = AboutRoom(show: { [weak view] in view?.alphaValue = $0 ? 1 : 0 },
                             visit: { NSWorkspace.shared.open($0) })
        self.window = window
        self.view = view
        self.room = room
        room.open(in: view)
    }
}

extension AboutWindow: NSWindowDelegate {
    func windowDidMove(_: Notification) {
        guard room?.loaded == true, let window,
              let top = NSScreen.screens.first?.frame.maxY else { return }
        let time = ProcessInfo.processInfo.systemUptime * 1000
        view?.evaluateJavaScript(
            "window.meatboxRoom.moved(\(window.frame.minX), \(top - window.frame.maxY), \(time))",
            completionHandler: nil
        )
    }

    func windowShouldClose(_: NSWindow) -> Bool {
        guard let room, let view, room.loaded, closing == nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return true }
        room.turnLightsOut(in: view)
        closing = Task { [weak window] in
            try await Task.sleep(for: AboutRoom.lightsOut)
            window?.close()
        }
        return false
    }

    func windowWillClose(_: Notification) {
        closing?.cancel()
        closing = nil
        room = nil
        view = nil
        window?.contentView = nil
        window = nil
    }
}

private final class RoomWindow: NSWindow {
    override func cancelOperation(_: Any?) {
        performClose(nil)
    }
}

private final class RoomView: WKWebView {
    private var press: NSEvent?

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        press = event
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let window else { return }
        let start = press.locationInWindow
        let point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        self.press = nil
        releaseOutside(event)
        window.performDrag(with: press)
    }

    private func releaseOutside(_ event: NSEvent) {
        guard let release = NSEvent.mouseEvent(
            with: .leftMouseUp, location: NSPoint(x: -1, y: -1), modifierFlags: [],
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
            eventNumber: event.eventNumber, clickCount: 1, pressure: 0
        ) else { return }
        super.mouseUp(with: release)
    }
}
