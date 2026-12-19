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

    @MainActor
    @Test(arguments: [
        ("<style>table{width:100%}</style><table><tr><td>Black text</table>", false),
        (
            "<style>body{--accent:#c04020;background:#fff;color:#111}h1{color:var(--accent)}"
                + "</style><h1>Local accent</h1>",
            false
        ),
        ("<style>td{color:var(--foreground)}</style><table><tr><td>Host</table>", true),
        ("<style>html{background:transparent}p{color:#222}</style><p>Dark text</p>", false),
        ("<style>body{background:rgba(255,255,255,.2);color:#111}</style><p>Tint</p>", false),
        (
            "<style>.badge{--accent:red}h1{color:var(--accent)}</style>"
                + "<h1>Host accent</h1><span class=badge>Badge</span>",
            true
        ),
        ("<style>.badge{--accent:#b00000;color:var(--accent)}</style><p class=badge>Own", false),
        (
            "<style>.card{& .badge{--accent:#b00000;color:var(--accent)}}</style>"
                + "<div class=card><p class=badge>Nested",
            false
        ),
    ])
    func unthemedBriefStaysReadable(html: String, injected: Bool) async throws {
        let web = try await BriefPage().render(html, width: 390)
        let check = """
        (() => {
          const rgb = s => s.match(/[\\d.]+/g).map(Number);
          const light = ([r, g, b]) => {
            const [x, y, z] = [r, g, b].map(v => v / 255)
              .map(v => v <= .03928 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4);
            return .2126 * x + .7152 * y + .0722 * z;
          };
          const canvas = [document.body, document.documentElement]
            .map(e => getComputedStyle(e).backgroundColor).reduceRight((under, color) => {
              const [r, g, b, a = 1] = rgb(color);
              return [r, g, b].map((v, i) => v * a + under[i] * (1 - a));
            }, [255, 255, 255]);
          const text = document.querySelector("td,h1,p");
          const [a, b] = [light(canvas), light(rgb(getComputedStyle(text).color))];
          return (Math.max(a, b) + .05) / (Math.min(a, b) + .05);
        })()
        """
        let contrast = try await web.evaluateJavaScript(check) as? Double ?? 0
        #expect(contrast >= 4.5)
        let themed = try await web.evaluateJavaScript(
            "!!document.getElementById('meatbox-theme')"
        ) as? Bool
        #expect(themed == injected)
    }

    @MainActor
    @Test func authorLayersBeatHostLayers() async throws {
        let html = "<style>@layer base{body{background:#123456}}h1{color:var(--accent)}</style>"
            + "<h1>Layered</h1><span class=badge style='--accent:red'>Badge</span>"
        let web = try await BriefPage().render(html, width: 390)
        let check = """
        [getComputedStyle(document.body).backgroundColor,
         getComputedStyle(document.querySelector("h1")).color,
         document.head.firstElementChild.id].join(" ")
        """
        let result = try await web.evaluateJavaScript(check) as? String
        #expect(result == "rgb(18, 52, 86) rgb(183, 165, 255) meatbox-theme")
    }
#endif
