import MeatboxCore
import SwiftUI

struct ReaderPalette {
    let tokens: DesignTokens
    static let attached = ReaderPalette(tokens: DesignTokens(.attached))
    var coloredStatus: Bool {
        tokens.surface == .attached
    }

    var text: Color {
        Color(sRGB: tokens.text)
    }

    var detail: Color {
        Color(sRGB: tokens.detail)
    }

    var metadata: Color {
        Color(sRGB: tokens.metadata)
    }

    var well: Color {
        Color(sRGB: tokens.card)
    }

    var separator: Color {
        Color(sRGB: tokens.separator)
    }

    var controlBorder: Color {
        Color(sRGB: tokens.controlBorder)
    }

    var hover: Color {
        Color(sRGB: tokens.hover)
    }

    var selection: Color {
        Color(sRGB: tokens.selection)
    }

    var received: Color {
        Color(sRGB: tokens.received)
    }

    var attention: Color {
        Color(sRGB: tokens.attention)
    }

    var problem: Color {
        Color(sRGB: tokens.problem)
    }

    var accent: Color {
        Color(sRGB: tokens.accent)
    }

    var accentInk: Color {
        Color(sRGB: tokens.accentInk)
    }
}

extension EnvironmentValues {
    @Entry var palette = ReaderPalette(tokens: DesignTokens(.light))
    @Entry var readerHeight: CGFloat = 0
    @Entry var briefHeight: CGFloat = ReaderMeasurements.maximum
}

struct ReaderDivider: View {
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Rectangle().fill(contrast == .increased ? palette.metadata : palette.separator)
            .frame(height: 1 / scale)
            .accessibilityHidden(true)
    }
}

struct ReaderFocusRing: ViewModifier {
    let active: Bool
    var outset: CGFloat = 0
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content.focusEffectDisabled().overlay {
            if active {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.accent, lineWidth: 2)
                    .padding(-outset).allowsHitTesting(false)
            }
        }
    }
}

struct ReaderButton: ButtonStyle {
    var primary = false
    var selected: Bool?
    var row = false
    var link = false
    var tinted = false
    var square = false
    var height: CGFloat?
    var quietLink = false
    static var quiet: Self {
        ReaderButton(link: true, height: 30, quietLink: true)
    }

    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var enabled
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let bordered = selected == nil && !(primary || row || link || tinted)
        let rest = bordered ? palette.well : Color.clear
        let fill = selected == true ? palette.selection : hovering && enabled ? palette.hover : rest
        let shape = RoundedRectangle(cornerRadius: row ? 0 : 10, style: .continuous)
        #if os(macOS)
            let side = Appearance.actionHeight
        #else
            let side = Appearance.target
        #endif
        let ink = enabled ? palette.accentInk : palette.metadata
        let actionFill = enabled ? palette.accent : palette.well
        let tint = configuration.role == .destructive ? palette.problem : palette.accent
        let label = quietLink ? palette.detail : link || tinted ? tint : palette.text
        configuration.label
            .font(quietLink ? .system(size: 13, weight: .medium) :
                primary || tinted ? Appearance.action : Appearance.section)
            .foregroundStyle(primary || !enabled ? ink : label)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, row || link || square ? 0 : 12)
            .padding(.vertical, row || square ? 0 : 4)
            .frame(width: square ? side : nil, height: square ? side : nil)
            .frame(minWidth: Appearance.target,
                   minHeight: height ??
                       (primary || tinted ? Appearance.actionHeight : Appearance.target))
            .background(primary ? actionFill : fill, in: shape)
            .overlay {
                if bordered {
                    shape
                        .strokeBorder(palette.controlBorder)
                        .allowsHitTesting(false)
                } else if primary, !enabled {
                    shape.strokeBorder(palette.separator, lineWidth: 1 / scale)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .animation(reduced ? nil : .easeOut(duration: 0.1), value: hovering)
            .onHover { hovering = $0 }
            .brightness(configuration.isPressed ? -0.12 : 0)
            .animation(reduced || configuration.isPressed ? nil : .easeOut(duration: 0.12),
                       value: configuration.isPressed)
    }
}

struct StatusPill: View {
    let status: InboxStatus

    @Environment(\.palette) private var palette
    @Environment(\.colorSchemeContrast) private var contrast

    private var style: (symbol: String, color: Color) {
        switch status {
        case .unknown: ("questionmark.circle", palette.metadata)
        case .received: ("checkmark.circle", palette.received)
        case .conflict, .unavailable: ("exclamationmark.triangle", palette.problem)
        case .open, .update: ("exclamationmark.triangle", palette.attention)
        case .reply, .agent, .pending, .correction, .question, .confirmation, .waitingForMac,
             .expired:
            ("clock", palette.metadata)
        case .reference, .retired, .cancelled, .replaced, .handled: ("archivebox", palette.metadata)
        }
    }

    var body: some View {
        let tint = style.color
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: style.symbol).font(.system(size: 12)).accessibilityHidden(true)
            let title = status.unconfirmedDelivery.map { "Saved · \($0.label)" } ?? status.rawValue
            Text(title).font(Appearance.metadata)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(!palette.coloredStatus || contrast == .increased ? palette.text : tint)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

struct ProjectBadge: View {
    let mark: ProjectMark
    var compact = false
    @Environment(\.colorScheme) private var scheme
    private static let colors = [0x4979CC, 0x9B61BC, 0x209B75, 0x328DCD,
                                 0xB47915, 0xA35876, 0x168E99, 0xCE5863]

    var body: some View {
        let index = Int(mark.paletteIndex.magnitude % UInt(Self.colors.count))
        let color = Color(sRGB: Self.colors[index])
        Text(mark.initials)
            .font(compact ? .system(size: 10.5, weight: .semibold) : Appearance.section)
            .lineLimit(1).minimumScaleFactor(0.5)
            .frame(width: compact ? 22 : Appearance.mark, height: compact ? 22 : Appearance.mark)
            .background(color.opacity(scheme == .dark ? 0.4 : 0.2),
                        in: .rect(cornerRadius: compact ? 6 : Appearance.radius))
            .accessibilityLabel(mark.name)
    }
}

extension AnswerPayload {
    var choiceId: String? {
        guard case let .choice(choice) = self else { return nil }
        return choice.selectedChoiceId
    }
}

struct ReaderMeasurements: PreferenceKey, Equatable {
    static let defaultValue = ReaderMeasurements()
    static let minimumText: CGFloat = 64
    #if os(macOS)
        static let minimum: CGFloat = 150
        static let maximum: CGFloat = 320
    #else
        static let minimum: CGFloat = 140
        static let maximum = Appearance.evidenceHeight
    #endif
    var decision: CGFloat?
    var content: CGFloat?
    var previews: [CGRect] = []
    var hasTextPreview = false

    static func reduce(value: inout Self, nextValue: () -> Self) {
        let next = nextValue()
        value.decision = next.decision ?? value.decision
        value.content = next.content ?? value.content
        value.previews += next.previews
        value.hasTextPreview = value.hasTextPreview || next.hasTextPreview
    }

    func previewHeight(available: CGFloat, prioritize: Bool) -> CGFloat {
        guard let end = decision ?? content else { return Self.maximum }
        return DecisionCardPresentation.evidencePreviewHeight(
            viewport: available, decisionEnd: end, previews: previews,
            minimum: hasTextPreview ? Self.minimumText : Self.minimum,
            maximum: Self.maximum, prioritize: prioritize
        )
    }
}

extension View {
    func decisionBoundary(_ active: Bool = true) -> some View {
        background {
            if active {
                GeometryReader { proxy in
                    let bottom = proxy.frame(in: .named("readerContent")).maxY
                    Color.clear.preference(key: ReaderMeasurements.self,
                                           value: .init(decision: bottom))
                }
            }
        }
    }

    func readerContent() -> some View {
        coordinateSpace(name: "readerContent").background {
            GeometryReader { proxy in
                Color.clear.preference(key: ReaderMeasurements.self,
                                       value: .init(content: proxy.size.height))
            }
        }
    }
}

#if os(macOS)
    private struct ReaderBottomFade: ViewModifier {
        @Environment(\.palette) private var palette
        @State private var moreBelow = false

        func body(content: Content) -> some View {
            content
                .scrollIndicators(.automatic)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.visibleRect.maxY < geometry.contentSize.height - 1
                } action: { _, value in moreBelow = value }
                .overlay(alignment: .bottom) {
                    if moreBelow, palette.coloredStatus {
                        LinearGradient(colors: [.clear, Color(sRGB: palette.tokens.background)],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: Appearance.inset)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
    }
#endif

private struct ReaderScrollRestore: ViewModifier {
    let viewport: Binding<DraftViewport>?
    let restore: Bool
    @State private var position = ScrollPosition()

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onChange(of: viewport != nil, initial: true) {
                guard restore,
                      let offset = viewport?.wrappedValue.scrollAnchor.flatMap(Double.init),
                      offset.isFinite, offset > 0 else { return }
                position.scrollTo(y: offset)
            }
    }
}

struct ReaderScroll: ViewModifier {
    let viewport: Binding<DraftViewport>?
    var restore = true
    var prioritize = false
    @State private var height: CGFloat = 0
    @State private var briefHeight = ReaderMeasurements.maximum

    func body(content: Content) -> some View {
        content
            .environment(\.readerHeight, height)
            .environment(\.briefHeight, briefHeight)
            .backgroundPreferenceValue(ReaderMeasurements.self) { measurements in
                let next = measurements.previewHeight(
                    available: height, prioritize: prioritize
                )
                Color.clear.onChange(of: next, initial: true) { _, value in
                    if briefHeight != value {
                        briefHeight = value
                    }
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.containerSize.height
            } action: { _, value in height = value }
            .onScrollPhaseChange { _, phase, context in
                guard phase == .idle, let viewport else { return }
                let geometry = context.geometry
                let offset = Double(geometry.contentOffset.y + geometry.contentInsets.top)
                var next = viewport.wrappedValue
                guard next.updateScrollAnchor(offset: offset) else { return }
                viewport.wrappedValue = next
            }
            .modifier(ReaderScrollRestore(viewport: viewport, restore: restore))
        #if os(macOS)
            .modifier(ReaderBottomFade())
        #endif
    }
}

extension View {
    func readingText(alignment: Alignment = .center) -> some View {
        font(Appearance.body)
            .lineSpacing(Appearance.leading)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: Appearance.measure, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: alignment)
    }
}

extension Color {
    init(sRGB value: Int) {
        self.init(.sRGB, red: Double(value >> 16) / 255,
                  green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
}

extension View {
    func readerTypography(_ scheme: ColorScheme) -> some View {
        tracking(scheme == .dark ? 0.15 : 0)
            .lineSpacing(Appearance.leading)
    }
}
