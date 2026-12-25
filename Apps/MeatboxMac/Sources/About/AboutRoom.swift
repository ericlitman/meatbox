import WebKit

@MainActor
final class AboutRoom: NSObject {
    static let lightsOut = Duration.milliseconds(900)

    private let show: (Bool) -> Void
    private let visit: (URL) -> Void
    private var admitted = false
    private(set) var loaded = false

    init(show: @escaping (Bool) -> Void, visit: @escaping (URL) -> Void) {
        self.show = show
        self.visit = visit
    }

    static func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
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

    func open(in webView: WKWebView) {
        admitted = false
        webView.navigationDelegate = self
        webView.allowsLinkPreview = false
        if let page = Bundle.main.url(forResource: "About", withExtension: "html") {
            webView.loadFileURL(page, allowingReadAccessTo: page)
        }
    }

    func turnLightsOut(in webView: WKWebView) {
        webView.evaluateJavaScript("window.meatboxRoom.lightsOut()", completionHandler: nil)
    }
}

extension AboutRoom: WKNavigationDelegate {
    func webView(
        _: WKWebView, decidePolicyFor action: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        if !admitted {
            admitted = true
            return .allow
        }
        guard action.navigationType == .linkActivated, let url = action.request.url,
              url.scheme == "https", url.host() == "meatbox.app" else { return .cancel }
        visit(url)
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
        loaded = true
        Task {
            _ = try? await webView.callAsyncJavaScript(
                "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))",
                contentWorld: .defaultClient
            )
            show(true)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loaded = false
        show(false)
        open(in: webView)
    }
}
