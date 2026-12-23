#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Testing
    import WebKit

    @MainActor
    final class BriefPage: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        private var loaded: CheckedContinuation<Void, Error>?
        private var policy: WebBriefPolicy?

        func render(
            _ html: String, width: Int, height: Int = 480,
            surface: DesignTokens.Surface = .attached, appearance: NSAppearance? = nil
        ) async throws -> WKWebView {
            try await load(width: width, height: height, surface: surface, appearance: appearance) {
                $0.loadHTMLString(html, baseURL: nil)
            }
        }

        func render(
            policy: WebBriefPolicy, width: Int = 560, height: Int = 480,
            surface: DesignTokens.Surface = .attached
        ) async throws -> WKWebView {
            self.policy = policy
            return try await load(
                width: width, height: height, surface: surface, appearance: nil, policy: policy
            ) { $0.load(URLRequest(url: policy.url)) }
        }

        private func load(
            width: Int, height: Int, surface: DesignTokens.Surface,
            appearance: NSAppearance?, policy: WebBriefPolicy? = nil,
            start: (WKWebView) -> Void
        ) async throws -> WKWebView {
            _ = NSApplication.shared
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            if let policy {
                config.setURLSchemeHandler(self, forURLScheme: WebBriefPolicy.scheme)
                if policy.mode == .legacyStatic {
                    config.defaultWebpagePreferences.allowsContentJavaScript = false
                }
            }
            config.userContentController.addUserScript(WKUserScript(
                source: BriefStyle.injectionScript(for: DesignTokens(surface)),
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
            ))
            config.userContentController.addUserScript(WKUserScript(
                source: WebBriefPolicy.imageRendering,
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient
            ))
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: height),
                                configuration: config)
            web.appearance = appearance
            web.navigationDelegate = self
            try await withCheckedThrowingContinuation {
                loaded = $0
                start(web)
            }
            return web
        }

        func webView(_: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url, let resource = policy?.resource(for: url),
                  let response = HTTPURLResponse(
                      url: url, statusCode: 200, httpVersion: nil, headerFields: resource.headers
                  )
            else {
                task.didFailWithError(URLError(.unsupportedURL))
                return
            }
            task.didReceive(response)
            task.didReceive(resource.data)
            task.didFinish()
        }

        func webView(_: WKWebView, stop _: any WKURLSchemeTask) {}

        func webView(_: WKWebView, didFinish _: WKNavigation!) {
            loaded?.resume()
            loaded = nil
        }

        func webView(_: WKWebView, didFail _: WKNavigation!, withError error: Error) {
            loaded?.resume(throwing: error)
            loaded = nil
        }

        func webView(
            _: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error
        ) {
            loaded?.resume(throwing: error)
            loaded = nil
        }
    }

    func briefHTML(_ name: String) throws -> String {
        let data = try Data(contentsOf: cardsFolder.appending(path: "inbox.json"))
        let rows = try JSONDecoder().decode([CardFixture].self, from: data)
        let row = try #require(rows.first { $0.request.identity.requestId.stringValue == name })
        let item = try #require(row.request.evidence.attachments.first)
        guard case let .present(media) = item.availability else { throw InboxError.invalidMedia }
        let path = "blobs/" + media.digest.stringValue.suffix(64)
        return try String(contentsOf: cardsFolder.appending(path: path), encoding: .utf8)
    }

    func cssHex(_ color: Int) -> String {
        String(format: "#%06X", color)
    }

    func cssRGB(_ color: Int) -> String {
        "rgb(\((color >> 16) & 255), \((color >> 8) & 255), \(color & 255))"
    }

    @MainActor
    func evalBrief(_ web: WKWebView, _ script: String) async throws -> Any? {
        try await web.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }

    @MainActor
    func updateBriefTheme(_ web: WKWebView, surface: DesignTokens.Surface) async throws {
        _ = try await web.evaluateJavaScript(
            BriefStyle.updateScript(for: DesignTokens(surface)),
            in: nil, contentWorld: .defaultClient
        )
    }

    @MainActor
    func briefCardToken(_ web: WKWebView) async throws -> String {
        let script = """
        getComputedStyle(document.documentElement).getPropertyValue('--mb-card').trim()
        """
        return try await evalBrief(web, script) as? String ?? ""
    }

    @MainActor
    func briefKPIHasBase(_ web: WKWebView) async throws -> (column: Bool, padded: Bool) {
        let script = """
        (() => { const s = getComputedStyle(document.querySelector('.kpi'));
          return [s.flexDirection === 'column', s.paddingTop === '12px']; })()
        """
        let values = try #require(await evalBrief(web, script) as? [Bool])
        return (values[0], values[1])
    }

    let opaqueCanvasContrastScript = """
    (() => {
      const rgb = s => s.match(/[\\d.]+/g).map(Number);
      const lum = ([r, g, b]) => {
        const [x, y, z] = [r, g, b].map(v => v / 255)
          .map(v => v <= .03928 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4);
        return .2126 * x + .7152 * y + .0722 * z;
      };
      const ratio = (a, b) => {
        const [la, lb] = [lum(a), lum(b)];
        return (Math.max(la, lb) + .05) / (Math.min(la, lb) + .05);
      };
      const layers = [document.documentElement, document.body]
        .map(el => rgb(getComputedStyle(el).backgroundColor))
        .map(([r, g, b, a = 1]) => [r, g, b, a]);
      let out = [0, 0, 0, 0];
      for (const [r, g, b, a] of layers) {
        const na = a + out[3] * (1 - a);
        out = na === 0 ? [0, 0, 0, 0] : [
          (r * a + out[0] * out[3] * (1 - a)) / na, (g * a + out[1] * out[3] * (1 - a)) / na,
          (b * a + out[2] * out[3] * (1 - a)) / na, na
        ];
      }
      const canvas = out.slice(0, 3).map(Math.round);
      const h2 = rgb(getComputedStyle(document.querySelector('h2')).color);
      const p = rgb(getComputedStyle(document.querySelector('p')).color);
      return {
        opaque: out[3] === 1, canvas: `rgb(${canvas[0]}, ${canvas[1]}, ${canvas[2]})`,
        headingContrast: ratio(canvas, h2), bodyContrast: ratio(canvas, p)
      };
    })()
    """
#endif
