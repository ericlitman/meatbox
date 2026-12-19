import Foundation
import MeatboxCore
import Testing

private func contrast(_ first: Int, _ second: Int) -> Double {
    func luminance(_ color: Int) -> Double {
        func channel(_ shift: Int) -> Double {
            let value = Double((color >> shift) & 255) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
    let left = luminance(first) + 0.05
    let right = luminance(second) + 0.05
    return max(left, right) / min(left, right)
}

@Test(arguments: DesignTokens.Surface.allCases, [false, true])
func nativeAndBriefContrast(surface: DesignTokens.Surface, increased: Bool) {
    let tokens = DesignTokens(surface, increasedContrast: increased)
    let css = BriefStyle.properties(for: tokens)
    let names = """
    surface card raised ink ink-2 ink-3 line line-2 accent accent-soft accent-ink ok ok-soft warn
    warn-soft danger danger-soft s1 s2 s3 s4 s5 s6 background foreground muted-foreground secondary
    border primary destructive warning success radius font-sans font-mono
    """
    for key in names.split(whereSeparator: \.isWhitespace) {
        #expect(css["--\(key)"] != nil)
        #expect(css["--mb-\(key)"] == css["--\(key)"])
    }
    #expect(css["--card"] == String(format: "#%06X", tokens.card))
    #expect(css["--success"] == "var(--ok)")
    #expect(css["--primary"] == "var(--accent)")
    #expect(contrast(tokens.accentInk, tokens.accent) >= 4.5)
    #expect(contrast(tokens.accent, tokens.background) > 5)
    #expect(contrast(tokens.accent, tokens.card) > 5)
    #expect(BriefStyle.base.contains("scrollbar-color: var(--line-2) transparent"))
    if surface == .attached {
        #expect(contrast(tokens.accentInk, tokens.accent) >= 7)
        #expect(tokens.background == 0)
        #expect(tokens.card == 0x101012)
    }
    for background in [
        tokens.background,
        tokens.card,
        tokens.raised,
        tokens.selection,
        tokens.hover,
    ] {
        let inks = [tokens.text, tokens.detail, tokens.metadata, tokens.accent, tokens.received,
                    tokens.attention, tokens.problem]
        for ink in inks {
            #expect(contrast(ink, background) >= 4.5)
        }
        #expect(contrast(tokens.controlBorder, background) >= 3)
    }
}

@Test(arguments: [
    "kpi-row", "kpi", "compare-table", "bar-stack", "timeline", "segmented", "options",
    "option", "pill", "badge", "status", "dot", "phone-frame",
])
func unstyledSemanticBriefKit(selector: String) {
    #expect(BriefStyle.base.contains("@layer meatbox-base"))
    #expect(BriefStyle.base.contains(".\(selector)"))
    #expect(BriefStyle.themeMetaName == "meatbox-theme")
    #expect(BriefStyle.injectionScript(for: DesignTokens(.attached))
        .contains(BriefStyle.themeMetaName))
    #expect(!BriefStyle.updateScript(for: DesignTokens(.light)).contains("createElement"))
}
