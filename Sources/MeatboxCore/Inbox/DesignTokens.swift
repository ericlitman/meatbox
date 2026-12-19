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
            "success": "ok", "selection": "accent-soft", "received": "ok", "attention": "warn",
            "problem": "danger",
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
        margin: 14px; color: var(--ink); background: var(--card);
        font: -apple-system-body; font-family: var(--font-sans); line-height: 1.45;
        font-variant-numeric: tabular-nums; overflow-wrap: break-word;
        caret-color: var(--accent);
      }
      :where(html,body,.table-wrap) {
        scrollbar-width: thin; scrollbar-color: var(--line-2) transparent;
      }
      :where(body) ::selection { color: var(--ink); background: var(--accent-soft) }
      :where(h1,h2,h3,p,figure) { margin: 0 0 12px }
      :where(h1) { font-size: 1.375rem }
      :where(h2,h3) { font-size: 1.125rem }
      :where(code,pre,a) { overflow-wrap: anywhere }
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
      :where(.options) { display: flex; flex-wrap: wrap; gap: 8px }
      :where(.option) { flex: 1 1 12rem; min-width: 0 }
      :where(.kpi-row) {
        display: grid; grid-template-columns: repeat(auto-fit, minmax(10.5rem, 1fr));
        gap: 10px; margin: 0 0 12px;
      }
      :where(.kpi) {
        display: flex; flex-direction: column; gap: 2px; padding: 12px; min-width: 0;
        background: var(--raised); border: 1px solid var(--line); border-radius: var(--radius);
      }
      :where(.kpi-label) {
        display: block; font-size: .75rem; font-weight: 500; color: var(--ink-3);
      }
      :where(.kpi-value,.kpi strong) {
        display: block; font-size: 1.375rem; font-weight: 600; line-height: 1.2;
        color: var(--ink); font-variant-numeric: tabular-nums;
      }
      :where(.kpi-sub) { display: block; font-size: .75rem; color: var(--ink-2) }
      :where(.segmented) { display: inline-flex; flex-wrap: wrap; gap: 6px; margin: 0 0 12px }
      :where(.table-wrap) { overflow-x: auto; max-width: 100% }
      :where(table,.compare-table) { width: 100%; border-collapse: collapse; margin: 0 0 12px }
      :where(th,td) { padding: 7px 8px; text-align: start; border-bottom: 1px solid var(--line) }
      :where(th) {
        font-size: .75rem; font-weight: 600; color: var(--ink-3);
        border-bottom: 1px solid var(--line-2);
      }
      :where(th:first-child,td:first-child) { padding-inline-start: 0 }
      :where(th:last-child,td:last-child) { padding-inline-end: 0 }
      :where(th,.pill,.badge,.status,.num) { white-space: nowrap }
      :where(.num) { text-align: end; font-variant-numeric: tabular-nums }
      :where(.win) { color: var(--ok); font-weight: 600 }
      :where(.bar-stack) { display: flex; overflow: hidden; border-radius: var(--radius) }
      :where(.timeline) {
        display: grid; gap: 10px; margin: 0 0 14px; padding-inline-start: 16px;
        border-inline-start: 2px solid var(--line);
      }
      :where(.tl-time) {
        display: block; font-size: .75rem; color: var(--ink-3); font-variant-numeric: tabular-nums;
      }
      :where(.tl-title) { display: block; font-weight: 600; color: var(--ink) }
      :where(.tl-note) { display: block; font-size: .875rem; color: var(--ink-2) }
      :where(.pill,.badge,.status) {
        display: inline-flex; align-items: center; gap: 4px; padding: 4px 8px;
        border-radius: 1em; background: var(--raised); color: var(--ink-2);
      }
      :where(.status.ok) { background: var(--ok-soft); color: var(--ok) }
      :where(.status.warn) { background: var(--warn-soft); color: var(--warn) }
      :where(.status.danger) { background: var(--danger-soft); color: var(--danger) }
      :where(.status.accent) { background: var(--accent-soft); color: var(--accent) }
      :where(body > :first-child) { margin-top: 0 }
      :where(body > :last-child) { margin-bottom: 0 }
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
          if (!root || document.getElementById("meatbox-theme")) return;
          const values = \#(serialized(tokens));
          const states = new RegExp("::[\\w-]+(\\([^)]*\\))?|:(focus-visible|focus-within|" +
            "hover|focus|active|checked|visited|target)(?![\\w-])", "g");
          const resolve = (selector, parent) => !parent ? selector :
            selector.includes("&") ? selector.replace(/&/g, ":is(" + parent + ")") :
              ":is(" + parent + ") :is(" + selector + ")";
          const matches = selector => {
            try {
              const found = [...document.querySelectorAll(selector.replace(states, ""))];
              if (found.length) return found;
            } catch {}
            return [root];
          };
          const unresolved = (elements, text) => [...text.matchAll(/var\(\s*(--[\w-]+)/g)]
            .some(([, name]) => name in values && elements.some(element =>
              !getComputedStyle(element).getPropertyValue(name).trim()));
          const visit = (rules, parent) => [...rules].some(rule => {
            try {
              if (rule instanceof CSSImportRule) return visit(rule.styleSheet.cssRules, parent);
              const selector = rule instanceof CSSStyleRule ?
                resolve(rule.selectorText, parent) : parent;
              return rule instanceof CSSStyleRule &&
                unresolved(matches(selector), rule.style.cssText) ||
                !!rule.cssRules && visit(rule.cssRules, selector);
            } catch { return false; }
          });
          const plain = !document.querySelector('style,link[rel~="stylesheet" i],[style]');
          const themed = plain || [...document.styleSheets].some(sheet => {
            try { return visit(sheet.cssRules); } catch { return false; }
          }) || [...document.querySelectorAll("[style]")]
            .some(element => unresolved([element], element.style.cssText));
          if (!themed) return;
          const style = Object.assign(document.createElement("style"), { id: "meatbox-theme" });
          const base = '\#(base.replacingOccurrences(of: "\n", with: " "))';
          globalThis.applyMeatboxTheme = properties => {
            const rules = Object.entries(properties).map(([key, value]) => key + ":" + value);
            style.textContent = "@layer meatbox-tokens, meatbox-base;" +
              "@layer meatbox-tokens{:root{" + rules.join(";") + "}}" + base;
          };
          globalThis.applyMeatboxTheme(values);
          (document.head || root).prepend(style);
        })();
        """#
    }

    private static func serialized(_ tokens: DesignTokens) -> String {
        var values = properties(for: tokens)
        values["color-scheme"] = tokens.surface == .light ? "light" : "dark"
        let pairs = values.sorted { $0.key < $1.key }
            .map { "\"\($0.key)\":\"\($0.value)\"" }.joined(separator: ",")
        return "{" + pairs + "}"
    }

    public static func updateScript(for tokens: DesignTokens) -> String {
        "globalThis.applyMeatboxTheme?.(\(serialized(tokens)));"
    }
}
