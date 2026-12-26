import MeatboxCore
import SwiftUI

extension EnvironmentValues {
    @Entry var cardFocus: FocusState<MacCardFocus?>.Binding?
}

private struct CardFocusTarget: ViewModifier {
    let target: MacCardFocus
    @Environment(\.cardFocus) private var focus

    func body(content: Content) -> some View {
        if let focus {
            content.focused(focus, equals: target)
        } else {
            content
        }
    }
}

private struct CardFocusOwner: ViewModifier {
    let surface: MacSurface
    let scroller: ScrollViewProxy
    @FocusState private var focus: MacCardFocus?

    func body(content: Content) -> some View {
        content.environment(\.cardFocus, $focus)
            .onChange(of: focus) {
                surface.cardFocus = focus
                if let focus {
                    scroller.scrollTo(focus)
                }
            }
            .onChange(of: surface.cardFocus) { focus = surface.cardFocus }
    }
}

extension View {
    func cardFocus(_ target: MacCardFocus) -> some View {
        modifier(CardFocusTarget(target: target))
    }

    @ViewBuilder func cardFocusButton(
        _ target: MacCardFocus, enabled: Bool = true
    ) -> some View {
        if NSApp.isFullKeyboardAccessEnabled {
            cardFocus(target)
        } else {
            focusable(enabled, interactions: .edit).cardFocus(target)
        }
    }

    func ownsCardFocus(_ surface: MacSurface, scroller: ScrollViewProxy) -> some View {
        modifier(CardFocusOwner(surface: surface, scroller: scroller))
    }
}

struct CardPager: View {
    let surface: MacSurface
    var showsPosition = true

    var body: some View {
        if let (rows, index) = surface.place {
            HStack(spacing: 0) {
                step("Previous card", symbol: "chevron.up", offset: -1)
                if showsPosition {
                    Text(verbatim: "\(rows.count) of \(rows.count)").hidden()
                        .overlay { Text(verbatim: "\(index + 1) of \(rows.count)") }
                        .font(Appearance.metadata).monospacedDigit()
                }
                step("Next card", symbol: "chevron.down", offset: 1)
            }
            .fixedSize()
        }
    }

    private func step(_ title: String, symbol: String, offset: Int) -> some View {
        let enabled = surface.neighbor(offset) != nil
        return Button { surface.workspace.coordinator?.panel.step(offset) } label: {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: Appearance.target, height: Appearance.target)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .help(title)
    }
}

struct ShortcutHint: View {
    let shortcut: GlobalShortcutController

    var body: some View {
        if let label = shortcut.label {
            Text(verbatim: label).font(Appearance.metadata).fixedSize().accessibilityHidden(true)
        }
    }
}
