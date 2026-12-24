import AppKit
import WebKit

@MainActor
final class AboutWindow: NSObject {
    private var window: NSWindow?
    private var room: RoomView?
    private var admitted = false
    private var loaded = false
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
        let room = RoomView(frame: NSRect(x: 0, y: 0, width: 720, height: 480),
                            configuration: configuration())
        room.navigationDelegate = self
        room.allowsLinkPreview = false
        room.alphaValue = 0
        window.contentView = room
        window.center()
        self.window = window
        self.room = room
        if let page = Bundle.main.url(forResource: "About", withExtension: "html") {
            room.loadFileURL(page, allowingReadAccessTo: page)
        }
    }

    private func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.tabFocusesLinks = true
        let info = Bundle.main.infoDictionary ?? [:]
        let about = [
            "name": "CFBundleDisplayName", "version": "CFBundleShortVersionString",
            "build": "CFBundleVersion", "copyright": "NSHumanReadableCopyright",
        ].mapValues { info[$0] as? String ?? "" }
        guard let json = try? JSONEncoder().encode(about),
              let object = String(bytes: json, encoding: .utf8) else { return configuration }
        configuration.userContentController.addUserScript(WKUserScript(
            source: """
            window.meatboxAbout = \(object)
            addEventListener('contextmenu', event => event.preventDefault())
            """,
            injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        return configuration
    }
}

extension AboutWindow: NSWindowDelegate {
    func windowDidMove(_: Notification) {
        guard loaded, let window, let top = NSScreen.screens.first?.frame.maxY else { return }
        let time = ProcessInfo.processInfo.systemUptime * 1000
        room?.evaluateJavaScript(
            "window.meatboxRoom.moved(\(window.frame.minX), \(top - window.frame.maxY), \(time))",
            completionHandler: nil
        )
    }

    func windowShouldClose(_: NSWindow) -> Bool {
        guard loaded, closing == nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return true }
        room?.evaluateJavaScript("window.meatboxRoom.lightsOut()", completionHandler: nil)
        closing = Task { [weak window] in
            try await Task.sleep(for: .milliseconds(900))
            window?.close()
        }
        return false
    }

    func windowWillClose(_: Notification) {
        closing?.cancel()
        closing = nil
        admitted = false
        loaded = false
        room = nil
        window?.contentView = nil
        window = nil
    }
}

extension AboutWindow: WKNavigationDelegate {
    func webView(
        _: WKWebView, decidePolicyFor action: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        if !admitted {
            admitted = true
            return .allow
        }
        guard action.navigationType == .linkActivated, let url = action.request.url,
              url.scheme == "https", url.host() == "meatbox.app" else { return .cancel }
        NSWorkspace.shared.open(url)
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
        loaded = true
        Task {
            _ = try? await webView.callAsyncJavaScript(
                "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))",
                contentWorld: .defaultClient
            )
            webView.alphaValue = 1
        }
    }

    func webViewWebContentProcessDidTerminate(_: WKWebView) {
        loaded = false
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
