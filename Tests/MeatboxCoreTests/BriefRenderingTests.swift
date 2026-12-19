#if os(macOS)
    import MeatboxCore
    import Testing
    import WebKit

    @MainActor
    private final class BriefPage: NSObject, WKNavigationDelegate {
        private var loaded: CheckedContinuation<Void, Error>?

        func render(
            _ html: String, width: Int, height: Int = 480,
            surface: DesignTokens.Surface = .attached
        ) async throws -> WKWebView {
            _ = NSApplication.shared
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController.addUserScript(WKUserScript(
                source: BriefStyle.injectionScript(for: DesignTokens(surface)),
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
            ))
            let frame = CGRect(x: 0, y: 0, width: width, height: height)
            let web = WKWebView(frame: frame, configuration: config)
            web.navigationDelegate = self
            try await withCheckedThrowingContinuation {
                loaded = $0
                web.loadHTMLString(html, baseURL: nil)
            }
            return web
        }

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

    @MainActor
    @Test(arguments: [390, 1440])
    func semanticBriefLayout(width: Int) async throws {
        let html = """
        <!doctype html><div class="kpi-row"><div class="kpi">
        <span class="kpi-label">Copies</span><span class="kpi-value">120</span>
        <span class="kpi-sub">Last week</span></div></div>
        <div class="table-wrap"><table class="compare-table"><tr>
        <th>Stock and paper weight<th>Estimated cost per sheet<th>Status
        <tr><td>Cover<td>$1<td><span class="status ok">Ready for print</span></table></div>
        """
        let web = try await BriefPage().render(html, width: width)
        let layout = """
        (() => {
          const rect = s => document.querySelector(s).getBoundingClientRect();
          const range = document.createRange();
          range.selectNodeContents(document.querySelector(".status.ok"));
          return rect(".kpi-label").bottom <= rect(".kpi-value").top &&
            rect(".kpi-value").bottom <= rect(".kpi-sub").top &&
            range.getClientRects().length === 1 &&
            document.documentElement.scrollWidth <= innerWidth;
        })()
        """
        let fits = try await web.evaluateJavaScript(layout) as? Bool
        #expect(fits == true)
    }

    private func briefHTML(_ name: String) throws -> String {
        let data = try Data(contentsOf: cardsFolder.appending(path: "inbox.json"))
        let rows = try JSONDecoder().decode([CardFixture].self, from: data)
        let row = try #require(rows.first { $0.request.identity.requestId.stringValue == name })
        let item = try #require(row.request.evidence.attachments.first)
        guard case let .present(media) = item.availability else { throw InboxError.invalidMedia }
        let path = "blobs/" + media.digest.stringValue.suffix(64)
        return try String(contentsOf: cardsFolder.appending(path: path), encoding: .utf8)
    }

    @MainActor
    @Test(arguments: DesignTokens.Surface.allCases)
    func proofRunFitsPreview(surface: DesignTokens.Surface) async throws {
        let attached = surface == .attached
        let web = try await BriefPage().render(
            briefHTML("semantic"), width: attached ? 560 : 780,
            height: attached ? 320 : 300, surface: surface
        )
        let fits = try await web.evaluateJavaScript(
            "document.documentElement.scrollHeight <= innerHeight"
        )
        #expect(fits as? Bool == true)
    }

    @MainActor
    @Test(arguments: ["tokens", "raw-404", "artwork"], [390, 1440])
    func authoredBriefStyles(name: String, width: Int) async throws {
        let html = try briefHTML(name)
        let web = try await BriefPage().render(html, width: width)
        let themed = try await web.evaluateJavaScript("!!document.getElementById('meatbox-theme')")
        #expect(themed as? Bool == (name == "tokens"))
        let check = name == "tokens" ? """
        (() => {
          const style = s => getComputedStyle(document.querySelector(s));
          return style("h2").color === "rgb(183, 165, 255)" &&
            style(".kpi-row").display === "flex" && style(".kpi-row").gap === "32px" &&
            style(".kpi").flexDirection === "column" && style(".kpi").padding === "12px" &&
            style(".compare-table").borderCollapse === "collapse" &&
            style("td").borderBottomColor === "rgb(128, 121, 105)" &&
            style(".status").display === "inline-flex";
        })()
        """ : "getComputedStyle(document.body).fontFamily.includes('Georgia')"
        let preserved = try await web.evaluateJavaScript(check) as? Bool
        #expect(preserved == true)
    }
#endif
