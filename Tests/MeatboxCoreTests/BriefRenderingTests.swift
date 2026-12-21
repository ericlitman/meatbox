#if os(macOS)
    import CryptoKit
    import Foundation
    @testable import MeatboxCore
    import Testing
    import WebKit

    @MainActor
    @Test(arguments: [390, 1440], [DesignTokens.Surface.dark, .light])
    func wideBriefColumns(width: Int, surface: DesignTokens.Surface) async throws {
        let data = Data("""
        <!doctype html><meta name="meatbox-theme" content="tokens base">
        <table style="width:900px;table-layout:fixed"><tr><td>Day<td>Week<td>Month<td>Year</table>
        """.utf8)
        let policy = try WebBriefPolicy(request: desktopBriefRequest(data),
                                        attachmentId: AttachmentId("brief"), html: data)
        let web = try await BriefPage().render(policy: policy, width: width, surface: surface)
        for theme in [surface, surface == .dark ? .light : .dark] {
            if theme != surface {
                try await updateBriefTheme(web, surface: theme)
            }
            #expect(try await briefCardToken(web) == cssHex(DesignTokens(theme).card))
            let check = """
            (() => {
              const last = document.querySelector('td:last-child');
              scrollTo(0, 0);
              const clipped = last.getBoundingClientRect().right > innerWidth;
              scrollTo(document.documentElement.scrollWidth, 0);
              return clipped === \(width == 390) && (scrollX > 0) === clipped &&
                last.getBoundingClientRect().right <= innerWidth;
            })()
            """
            #expect(try await evalBrief(web, check) as? Bool == true)
        }
    }

    @MainActor
    @Test(arguments: [1, 20])
    func briefPreviewOverflow(sections: Int) async throws {
        let html = "<!doctype html>" + String(repeating: "<section><h2>Proof</h2>" +
            "<p>Check the margin.</p></section>", count: sections)
        let web = try await BriefPage().render(html, width: 390, height: 240)
        let check = """
        (() => {
          const root = document.documentElement;
          const tall = root.scrollHeight > innerHeight;
          scrollTo(0, root.scrollHeight);
          return tall === \(sections > 1) && (scrollY > 0) === tall &&
            document.querySelector('section:last-of-type').getBoundingClientRect().bottom
              <= innerHeight;
        })()
        """
        #expect(try await evalBrief(web, check) as? Bool == true)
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
        #expect(try await evalBrief(web, layout) as? Bool == true)
    }

    @MainActor
    @Test(arguments: DesignTokens.Surface.allCases)
    func proofRunFitsPreview(surface: DesignTokens.Surface) async throws {
        let attached = surface == .attached
        let web = try await BriefPage().render(
            briefHTML("semantic"), width: attached ? 560 : 780,
            height: attached ? 320 : 300, surface: surface
        )
        #expect(try await evalBrief(
            web, "document.documentElement.scrollHeight <= innerHeight"
        ) as? Bool == true)
    }

    @MainActor
    @Test(arguments: ["tokens", "raw-404", "artwork"], [390, 1440])
    func authoredBriefStyles(name: String, width: Int) async throws {
        let web = try await BriefPage().render(briefHTML(name), width: width)
        let card = try await briefCardToken(web)
        if name == "tokens" {
            #expect(card == cssHex(DesignTokens(.attached).card))
            let check = """
            (() => {
              const s = q => getComputedStyle(document.querySelector(q));
              return s('h2').color === 'rgb(183, 165, 255)' &&
                s('.kpi-row').display === 'flex' && s('.kpi-row').columnGap === '32px' &&
                s('.kpi-row').rowGap === '32px' && s('.kpi').flexDirection === 'column' &&
                s('.kpi').paddingTop === '12px' &&
                s('.compare-table').borderCollapse === 'collapse' &&
                s('td').borderBottomColor === 'rgb(128, 121, 105)' &&
                s('.status').display === 'inline-flex';
            })()
            """
            #expect(try await evalBrief(web, check) as? Bool == true)
        } else {
            #expect(card.isEmpty)
            #expect(try await evalBrief(
                web, "getComputedStyle(document.body).fontFamily.includes('Georgia')"
            ) as? Bool == true)
        }
    }

    @MainActor
    @Test(arguments: [
        "<style>table{width:100%}</style><table><tr><td>Black text</table>",
        "<style>td{color:var(--foreground)}</style><table><tr><td>Host</table>",
        "<style>html{background:transparent}p{color:#222}</style><p>Dark text</p>",
        "<style>body{background:rgba(255,255,255,.2);color:#111}</style><p>Tint</p>",
        "<style>body{background:#fff}h1{color:var(--accent)}</style><h1>White canvas</h1>",
    ])
    func unthemedBriefStaysReadable(html: String) async throws {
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
        let contrast = try await evalBrief(web, check) as? Double ?? 0
        #expect(contrast >= 4.5)
        #expect(try await briefCardToken(web).isEmpty)
    }

    @MainActor
    @Test(arguments: DesignTokens.Surface.allCases)
    func optedInTokensModeAcrossSurfaces(surface: DesignTokens.Surface) async throws {
        let tokens = DesignTokens(surface)
        let appearance = surface == .attached ? NSAppearance(named: .aqua) : nil
        let cases = [
            ("body{color:var(--ink)}", tokens.card),
            ("body{background:var(--surface)}", tokens.background),
            ("h2{color:var(--accent)}", tokens.card),
            ("html{background:var(--surface)}", tokens.background),
        ]
        for (css, expectedCanvas) in cases {
            let html = "<!doctype html><head><meta name=\"meatbox-theme\" content=\"tokens\">"
                + "<style>\(css)</style></head><body><h2>Heading</h2><p>Body text</p>"
                + "<div class=\"kpi\"><span>Copies</span><strong>120</strong></div></body>"
            let web = try await BriefPage().render(
                html, width: 390, surface: surface, appearance: appearance
            )
            #expect(try await briefCardToken(web) == cssHex(tokens.card))
            let info = try #require(
                await evalBrief(web, opaqueCanvasContrastScript) as? [String: Any]
            )
            #expect(info["opaque"] as? Bool == true)
            #expect(info["canvas"] as? String == cssRGB(expectedCanvas))
            #expect((info["headingContrast"] as? Double ?? 0) >= 4.5)
            #expect((info["bodyContrast"] as? Double ?? 0) >= 4.5)
            let kpi = try await briefKPIHasBase(web)
            #expect(!kpi.column && !kpi.padded)
        }
    }

    @MainActor
    @Test(arguments: DesignTokens.Surface.allCases)
    func optedInTokensBaseModeAcrossSurfaces(surface: DesignTokens.Surface) async throws {
        let tokens = DesignTokens(surface)
        let appearance = surface == .attached ? NSAppearance(named: .aqua) : nil
        let documents = [
            "<!doctype html><head><meta name=\"MEATBOX-THEME\" "
                + "content=\"  BASE   Tokens  tokens \">"
                + "<style>h2{letter-spacing:1px}</style></head><body><h2>Heading</h2><p>Body</p>"
                + "<div class=\"kpi\">Copies<strong>120</strong></div></body>",
            "<meta name=\"meatbox-theme\" content=\"tokens base\">"
                + "<style>h2{letter-spacing:1px}</style><h2>Heading</h2><p>Body</p>"
                + "<div class=\"kpi\">Copies<strong>120</strong></div>",
        ]
        for html in documents {
            let web = try await BriefPage().render(
                html, width: 390, surface: surface, appearance: appearance
            )
            #expect(try await briefCardToken(web) == cssHex(tokens.card))
            let info = try #require(
                await evalBrief(web, opaqueCanvasContrastScript) as? [String: Any]
            )
            #expect(info["opaque"] as? Bool == true)
            #expect(info["canvas"] as? String == cssRGB(tokens.card))
            #expect((info["headingContrast"] as? Double ?? 0) >= 4.5)
            #expect((info["bodyContrast"] as? Double ?? 0) >= 4.5)
            let kpi = try await briefKPIHasBase(web)
            #expect(kpi.column && kpi.padded)
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func authorLayerOverridesHostLayers(inBody: Bool) async throws {
        let layerCSS = "<style>@layer app{:root{--accent:#c04020;background-color:#102030}"
            + ".kpi{padding:24px}}</style>"
        let html = inBody
            ? "<!doctype html><head><meta name=\"meatbox-theme\" content=\"tokens base\"></head>"
            + "<body>\(layerCSS)<div class=\"kpi\">Copies<strong>120</strong></div></body>"
            : "<!doctype html><head><meta name=\"meatbox-theme\" content=\"tokens base\">"
            + "\(layerCSS)</head><body><div class=\"kpi\">Copies<strong>120</strong></div></body>"
        let web = try await BriefPage().render(html, width: 390, surface: .attached)
        let probe = """
        (() => {
          const r = getComputedStyle(document.documentElement);
          const k = getComputedStyle(document.querySelector('.kpi'));
          return [r.getPropertyValue('--mb-card').trim(), r.getPropertyValue('--accent').trim(),
            r.backgroundColor, k.paddingTop];
        })()
        """
        #expect(try await evalBrief(web, probe) as? [String] == [
            cssHex(DesignTokens(.attached).card), "#c04020", "rgb(16, 32, 48)", "24px",
        ])
        try await updateBriefTheme(web, surface: .light)
        #expect(try await evalBrief(web, probe) as? [String] == [
            cssHex(DesignTokens(.light).card), "#c04020", "rgb(16, 32, 48)", "24px",
        ])
    }

    @MainActor
    @Test func liveThemeUpdatesTransitionAcrossSurfaces() async throws {
        let probe = """
        (() => { const r = getComputedStyle(document.documentElement);
          return [r.backgroundColor, r.color,
            getComputedStyle(document.querySelector('h2')).color]; })()
        """
        for (content, expectsBase) in [("tokens", false), ("tokens base", true)] {
            let html = "<!doctype html><head><meta name=\"meatbox-theme\" content=\"\(content)\">"
                + "<style>h2{color:var(--accent)}</style></head>"
                + "<body><h2>Heading</h2><div class=\"kpi\">Copies<strong>120</strong></div></body>"
            let web = try await BriefPage().render(html, width: 390, surface: .attached)
            for surface in [DesignTokens.Surface.attached, .dark, .light] {
                if surface != .attached {
                    try await updateBriefTheme(web, surface: surface)
                }
                let tokens = DesignTokens(surface)
                #expect(try await evalBrief(web, probe) as? [String] == [
                    cssRGB(tokens.card), cssRGB(tokens.text), cssRGB(tokens.accent),
                ])
                let kpi = try await briefKPIHasBase(web)
                #expect(kpi.column == expectsBase && kpi.padded == expectsBase)
            }
        }
        let web = try await BriefPage().render(
            "<style>h2{color:#222}</style><h2>Heading</h2>", width: 390, surface: .attached
        )
        for surface in [DesignTokens.Surface.attached, .dark, .light] {
            if surface != .attached {
                try await updateBriefTheme(web, surface: surface)
            }
            #expect(try await briefCardToken(web).isEmpty)
            #expect(try await evalBrief(
                web, "getComputedStyle(document.querySelector('h2')).color"
            ) as? String == "rgb(34, 34, 34)")
        }
    }

    private let untouchedThemeDocuments: [String] = [
        "<p style=\"font-weight:600\">Text</p>",
        "<link rel=\"stylesheet\" href=\"meatbox-brief://rev-1/sheet.css\"><p>Text</p>",
        """
        <!doctype html><head><meta name="meatbox-theme">\
        <style>p{font-weight:600}</style></head><body><p>Text</p></body>
        """,
        """
        <!doctype html><head><meta name="meatbox-theme" content="">\
        <style>p{font-weight:600}</style></head><body><p>Text</p></body>
        """,
        """
        <!doctype html><head><meta name="meatbox-theme" content="base">\
        <style>p{font-weight:600}</style></head><body><p>Text</p></body>
        """,
        """
        <!doctype html><head><meta name="meatbox-theme" content="tokens bogus">\
        <style>p{font-weight:600}</style></head><body><p>Text</p></body>
        """,
        """
        <!doctype html><head><style>p{font-weight:600}</style></head>\
        <body><p>Text</p><meta name="meatbox-theme" content="tokens"></body>
        """,
        """
        <!doctype html><head><meta name="meatbox-theme" content="bogus">\
        <meta name="meatbox-theme" content="tokens">\
        <style>p{font-weight:600}</style></head><body><p>Text</p></body>
        """,
        "<style>p{font-weight:600}</style><div id=\"meatbox-theme\"></div><p>Text</p>",
    ]

    @MainActor
    @Test(arguments: untouchedThemeDocuments)
    func nonOptingAndMalformedThemeMarkers(html: String) async throws {
        let web = try await BriefPage().render(html, width: 390, surface: .attached)
        #expect(try await briefCardToken(web).isEmpty)
    }

    @MainActor
    @Test func duplicateMetaAndDomIdCollisionBehavior() async throws {
        let tokensFirst = "<!doctype html><head><meta name=\"meatbox-theme\" content=\"tokens\">"
            + "<meta name=\"meatbox-theme\" content=\"tokens base\">"
            + "<style>p{font-weight:600}</style></head>"
            + "<body><div class=\"kpi\">Copies<strong>120</strong></div></body>"
        let tokensOnly = try await BriefPage().render(tokensFirst, width: 390, surface: .attached)
        #expect(try await briefCardToken(tokensOnly) == cssHex(DesignTokens(.attached).card))
        let tokensOnlyKpi = try await briefKPIHasBase(tokensOnly)
        #expect(!tokensOnlyKpi.column && !tokensOnlyKpi.padded)

        let optedCollision = "<meta name=\"meatbox-theme\" content=\"tokens\">"
            + "<style>h2{color:var(--accent)}</style><div id=\"meatbox-theme\"></div><h2>T</h2>"
        let optedWeb = try await BriefPage().render(optedCollision, width: 390, surface: .attached)
        #expect(try await briefCardToken(optedWeb) == cssHex(DesignTokens(.attached).card))
        #expect(try await evalBrief(
            optedWeb, "getComputedStyle(document.querySelector('h2')).color"
        ) as? String == cssRGB(DesignTokens(.attached).accent))

        let unstyledWeb = try await BriefPage().render(
            "<div id=\"meatbox-theme\"></div><div class=\"kpi\">Copies<strong>120</strong></div>",
            width: 390, surface: .attached
        )
        #expect(try await briefCardToken(unstyledWeb) == cssHex(DesignTokens(.attached).card))
        let unstyledKpi = try await briefKPIHasBase(unstyledWeb)
        #expect(unstyledKpi.column && unstyledKpi.padded)
    }

    @MainActor
    @Test func legacyStaticPolicyAppliesTokensAndBlocksPageScript() async throws {
        let html = "<!doctype html><head><meta name=\"meatbox-theme\" content=\"tokens\">"
            + "<style>h2{color:var(--accent)}</style></head><body><h2>Legacy</h2>"
            + "<script>document.body.dataset.ran='yes';</script></body>"
        let data = Data(html.utf8)
        let digest = try ContentDigest("sha256:" + SHA256.hash(data: data).hex)
        let byteSize = try JSONDecoder().decode(MediaCount.self, from: Data("\(data.count)".utf8))
        let item = try MeatboxCore.Attachment(
            id: AttachmentId("legacy-opted"), mediaType: "text/html; charset=utf-8", label: nil,
            accessibleDescription: "Legacy opted-in brief", asOf: nil, widthPx: nil, heightPx: nil,
            durationMs: nil, blindSafe: false,
            availability: .present(PresentMedia(digest: digest, byteSize: byteSize))
        )
        let req = try request(spec([choice("a", []), choice("b", [])]),
                              Evidence(declaredItemCount: nil, attachments: [item]))
        let policy = try WebBriefPolicy(request: req, attachmentId: item.id, html: data)
        #expect(policy.mode == .legacyStatic)

        let web = try await BriefPage().render(policy: policy, surface: .attached)
        for surface in [DesignTokens.Surface.attached, .light] {
            if surface != .attached {
                try await updateBriefTheme(web, surface: surface)
            }
            let tokens = DesignTokens(surface)
            #expect(try await briefCardToken(web) == cssHex(tokens.card))
            #expect(try await evalBrief(
                web, "getComputedStyle(document.querySelector('h2')).color"
            ) as? String == cssRGB(tokens.accent))
            #expect(try await evalBrief(web, "document.body.dataset.ran ?? null") is NSNull)
        }
    }

    @MainActor
    @Test func unstyledBriefIgnoresInvalidThemeMeta() async throws {
        let html = "<!doctype html><head><meta name=\"meatbox-theme\" content=\"bogus\"></head>"
            + "<body><div class=\"kpi\">Copies<strong>120</strong></div></body>"
        let web = try await BriefPage().render(html, width: 390, surface: .attached)
        #expect(try await briefCardToken(web) == cssHex(DesignTokens(.attached).card))
        let kpi = try await briefKPIHasBase(web)
        #expect(kpi.column && kpi.padded)
    }
#endif
