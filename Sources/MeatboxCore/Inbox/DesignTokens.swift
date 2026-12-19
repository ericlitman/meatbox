import Foundation

public struct DesignTokens: Equatable, Sendable {
    public enum Surface: CaseIterable, Sendable {
        case attached, dark, light
    }

    public static let step: CGFloat = 4
    public static let readerInset = step * 5
    public static let question: CGFloat = 22
    public static let body: CGFloat = 14
    public static let metadata: CGFloat = 12
    public let surface: Surface
    public let increasedContrast: Bool

    public init(_ surface: Surface, increasedContrast: Bool = false) {
        self.surface = surface
        self.increasedContrast = increasedContrast
    }

    private var light: Bool {
        surface == .light
    }

    private var attached: Bool {
        surface == .attached
    }

    public var background: Int {
        attached ? 0 : light ? 0xFFFFFF : 0x1C1C20
    }

    public var card: Int {
        attached ? 0x101012 : light ? 0xF3F3F5 : 0x25252A
    }

    public var raised: Int {
        attached ? 0x1C1C22 : light ? 0xFFFFFF : 0x323238
    }

    public var text: Int {
        if increasedContrast {
            return light ? 0 : 0xFFFFFF
        }
        return light ? 0x1C1C20 : 0xF7F7FA
    }

    public var detail: Int {
        increasedContrast ? text : light ? 0x404048 : 0xC4C4CE
    }

    public var metadata: Int {
        increasedContrast ? text : light ? 0x52525A : 0xB0B0BB
    }

    public var separator: Int {
        if increasedContrast {
            return controlBorder
        }
        return attached ? 0x29292F : light ? 0xDADAE0 : 0x44444C
    }

    public var controlBorder: Int {
        increasedContrast ? text : light ? 0x74747D : 0x898995
    }

    public var hover: Int {
        attached ? 0x151518 : light ? 0xEEEEF4 : 0x303036
    }

    public var selection: Int {
        attached ? 0x211C35 : light ? 0xEBE7FC : 0x383052
    }

    public var accent: Int {
        light ? 0x634BC6 : 0xB7A5FF
    }

    public var accentInk: Int {
        light ? 0xFFFFFF : 0x1A1530
    }

    public var received: Int {
        light ? 0x116A40 : 0x73D9AC
    }

    public var attention: Int {
        light ? 0x855000 : 0xFFD17C
    }

    public var problem: Int {
        light ? 0xB51B21 : 0xFF938F
    }

    public var series: [Int] {
        [accent, received, attention, problem, light ? 0x19659C : 0x80CAFF,
         light ? 0x9C3771 : 0xFFA5D6]
    }
}

public enum BriefStyle {
    public static func properties(for tokens: DesignTokens) -> [String: String] {
        let colors = [
            "surface": tokens.background, "card": tokens.card, "raised": tokens.raised,
            "ink": tokens.text, "ink-2": tokens.detail, "ink-3": tokens.metadata,
            "line": tokens.separator, "line-2": tokens.controlBorder, "accent": tokens.accent,
            "accent-ink": tokens.accentInk, "accent-soft": tokens.selection, "ok": tokens.received,
            "warn": tokens.attention, "danger": tokens.problem, "hover": tokens.hover,
        ]
        var values = colors.mapValues { String(format: "#%06X", $0) }
        for (index, color) in tokens.series.enumerated() {
            values["s\(index + 1)"] = String(format: "#%06X", color)
        }
        for name in ["ok", "warn", "danger"] {
            values["\(name)-soft"] = "color-mix(in srgb, var(--\(name)) 12%, var(--card))"
        }
        values["radius"] = "\(Int(DesignTokens.step * 3))px"
        values["font-sans"] = "-apple-system, system-ui, sans-serif"
        values["font-mono"] = "ui-monospace, monospace"
        let aliases = [
            "background": "surface", "foreground": "ink", "muted-foreground": "ink-3",
            "secondary": "raised", "border": "line-2", "primary": "accent",
            "destructive": "danger", "warning": "warn", "text": "ink", "detail": "ink-2",
            "metadata": "ink-3", "separator": "line", "control-border": "line-2",
            "selection": "accent-soft", "received": "ok", "attention": "warn", "problem": "danger",
        ]
        for (name, source) in aliases {
            values[name] = "var(--\(source))"
        }
        var result: [String: String] = [:]
        for (name, value) in values {
            result["--mb-\(name)"] = value
            result["--\(name)"] = value
        }
        return result
    }

    public static let base = """
    @layer meatbox-base {
      :where(body) {
        margin: 16px; color: var(--ink); background: var(--card);
        font: -apple-system-body; font-family: var(--font-sans); line-height: 1.45;
        font-variant-numeric: tabular-nums; overflow-wrap: anywhere;
        caret-color: var(--accent); scrollbar-color: var(--line-2) var(--card);
      }
      :where(body) ::selection { color: var(--ink); background: var(--accent-soft) }
      :where(h1,h2,h3,p,figure) { margin: 0 0 12px }
      :where(h1) { font-size: 1.375rem }
      :where(h2,h3) { font-size: 1.125rem }
      :where(code,pre) { font-family: var(--font-mono); white-space: pre-wrap }
      :where(a) { color: var(--accent); text-underline-offset: .18em }
      :where(button,input,select,textarea,.option) {
        font: inherit; color: var(--ink); background: var(--raised);
        border: 1px solid var(--line-2); border-radius: var(--radius); padding: 8px 12px;
      }
      :where(button:hover,.option:hover) { background: var(--hover) }
      :where([aria-pressed=true],[aria-selected=true],.selected) {
        border-color: var(--accent); background: var(--accent-soft)
      }
      :where(:focus-visible) { outline: 2px solid var(--accent); outline-offset: 2px }
      :where(.kpi-row,.segmented,.options) { display: flex; flex-wrap: wrap; gap: 8px }
      :where(.kpi,.option) { flex: 1 1 12rem; min-width: 0 }
      :where(.kpi strong) { display: block; font-size: 1.375rem }
      :where(table,.compare-table) { width: 100%; border-collapse: collapse }
      :where(th,td) { padding: 8px; text-align: start; border-bottom: 1px solid var(--line) }
      :where(.bar-stack) { display: flex; overflow: hidden; border-radius: var(--radius) }
      :where(.timeline) { display: grid; gap: 12px; padding-inline-start: 20px }
      :where(.pill,.badge,.status) {
        display: inline-flex; align-items: center; gap: 4px; padding: 4px 8px;
        border-radius: 1em; background: var(--raised); color: var(--ink-2);
      }
      :where(.dot) { width: .5em; height: .5em; border-radius: 50%; background: currentColor }
      :where(.phone-frame) { padding: 12px; border: 1px solid var(--line-2);
        border-radius: var(--radius); max-width: 100%; box-sizing: border-box }
      :where(img,video) { max-width: 100%; height: auto }
    }
    """

    public static func injectionScript(for tokens: DesignTokens) -> String {
        #"""
        (() => {
          const root = document.documentElement;
          const body = document.body;
          if (!root || !body || document.getElementById("meatbox-theme")) return;
          const authored = document.querySelectorAll('style,link[rel~="stylesheet" i]');
          const painted = [root,body].some(element => {
            const style = getComputedStyle(element);
            return style.backgroundImage !== "none" ||
              style.backgroundColor !== "rgba(0, 0, 0, 0)";
          });
          const plain = !authored.length && !painted;
          const source = [...document.querySelectorAll("style,[style]")]
            .map(node => node.localName === "style" ? node.textContent : node.style.cssText)
            .join("\n").replace(/\/\*[\s\S]*?\*\//g, "");
          const used = new Set(Array.from(source.matchAll(/var\(\s*(--[\w-]+)/g), m => m[1]));
          const computed = getComputedStyle(root);
          const values = \#(serialized(tokens));
          const missing = Object.keys(values).filter(key => !computed.getPropertyValue(key));
          if (!plain && !missing.some(key => used.has(key))) return;
          const style = document.createElement("style");
          style.id = "meatbox-theme";
          const base = plain ? '\#(base.replacingOccurrences(of: "\n", with: " "))' : "";
          globalThis.applyMeatboxTheme = properties => {
            const rules = missing.map(key => key + ":" + properties[key]).join(";");
            style.textContent = ":where(:root){" + rules + "}" + base;
          };
          globalThis.applyMeatboxTheme(values);
          (document.head || root).append(style);
        })();
        """#
    }

    private static func serialized(_ tokens: DesignTokens) -> String {
        let pairs = properties(for: tokens).sorted { $0.key < $1.key }
            .map { "\"\($0.key)\":\"\($0.value)\"" }.joined(separator: ",")
        return "{" + pairs + "}"
    }

    public static func updateScript(for tokens: DesignTokens) -> String {
        "globalThis.applyMeatboxTheme?.(\(serialized(tokens)));"
    }
}
