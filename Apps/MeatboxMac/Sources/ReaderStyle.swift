import MeatboxCore
import SwiftUI

struct ReaderPalette {
    var text = Color.primary
    var coloredStatus = false
    var detail = Appearance.detail
    var metadata = Appearance.detail
    var well = Appearance.well
    var separator = Appearance.separator
    var hover = Appearance.hover
    var selection = Appearance.selection
    var received = Color.green
    var attention = Color.orange
    var problem = Appearance.problem
}

extension EnvironmentValues {
    @Entry var palette = ReaderPalette()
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
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let bordered = selected == nil && !(primary || row || link || tinted)
        let rest = bordered ? palette.well : Color.clear
        let fill = selected == true ? palette.selection : hovering && enabled ? palette.hover : rest
        let shape = RoundedRectangle(cornerRadius: row ? 0 : 10, style: .continuous)
        #if os(macOS)
            let side = Appearance.actionHeight
            let dark = scheme == .dark || palette.coloredStatus
            let ink: Color = dark ? Color(sRGB: enabled ? 0x1A1530 : 0x8E8E99) :
                (enabled ? .white : Color(sRGB: 0x59595F))
            let darkDisabled = palette.coloredStatus ? 0x222228 : 0x2C2C32
            let actionFill: Color = dark ? Color(sRGB: enabled ? 0xB7A5FF : darkDisabled) :
                (enabled ? Color.meatbox : Color(sRGB: 0xE5E5EA))
        #else
            let side = Appearance.target
            let ink: Color = enabled ? (scheme == .dark ? .black : .white) :
                Color(sRGB: scheme == .dark ? 0x98989F : 0x59595F)
            let disabled = scheme == .light ? 0xE5E5EA :
                (palette.coloredStatus ? 0x1C1C22 : 0x1E1E24)
            let actionFill = enabled ? Color.meatbox : Color(sRGB: disabled)
        #endif
        let tint = configuration.role == .destructive ? palette.problem : Color.meatbox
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
                        .strokeBorder(contrast == .increased ? palette.metadata : palette.separator)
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
        case .reply, .agent, .pending, .correction, .question, .confirmation, .expired:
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
    #if os(macOS)
        static let minimum: CGFloat = 220
        static let maximum: CGFloat = 320
    #else
        static let minimum: CGFloat = 140
        static let maximum = Appearance.evidenceHeight
    #endif
    var decision: CGFloat?
    var content: CGFloat?
    var previews: [CGRect] = []

    static func reduce(value: inout Self, nextValue: () -> Self) {
        let next = nextValue()
        value.decision = next.decision ?? value.decision
        value.content = next.content ?? value.content
        value.previews += next.previews
    }

    func previewHeight(available: CGFloat, minimum: CGFloat = Self.minimum) -> CGFloat {
        guard let end = decision ?? content else { return Self.maximum }
        let before = previews.filter { $0.minY < end }
        guard !before.isEmpty else { return Self.maximum }
        let reserved = end - before.reduce(0) { $0 + $1.height }
        let share = (available - reserved) / CGFloat(before.count)
        return share >= minimum ? min(Self.maximum, share.rounded(.down)) : 0
    }
}

extension View {
    func readerContent() -> some View {
        coordinateSpace(name: "readerContent").background {
            GeometryReader { proxy in
                Color.clear.preference(key: ReaderMeasurements.self,
                                       value: .init(content: proxy.size.height))
            }
        }
    }
}

struct ReaderScroll: ViewModifier {
    let viewport: Binding<DraftViewport>?
    var restore = true
    var minimumPreview = ReaderMeasurements.minimum
    @Environment(\.palette) private var palette
    @State private var position = ScrollPosition()
    @State private var height: CGFloat = 0
    @State private var briefHeight = ReaderMeasurements.maximum

    func body(content: Content) -> some View {
        content
            .environment(\.readerHeight, height)
            .environment(\.briefHeight, briefHeight)
            .backgroundPreferenceValue(ReaderMeasurements.self) { measurements in
                let next = measurements.previewHeight(
                    available: height, minimum: minimumPreview
                )
                Color.clear.onChange(of: next, initial: true) { _, value in
                    if briefHeight != value {
                        briefHeight = value
                    }
                }
            }
        #if os(macOS)
            .scrollIndicators(palette.coloredStatus ? .never : .automatic)
        #endif
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.containerSize.height
            } action: { _, value in height = value }
            .scrollPosition($position)
            .onChange(of: viewport != nil, initial: true) {
                if restore, let offset = viewport?.wrappedValue.scrollAnchor.flatMap(Double.init) {
                    position.scrollTo(y: offset)
                }
            }
            .onScrollPhaseChange { _, phase, context in
                guard phase == .idle, let viewport else { return }
                let geometry = context.geometry
                let offset = max(0, geometry.contentOffset.y + geometry.contentInsets.top)
                guard offset > 0 || viewport.wrappedValue.scrollAnchor != nil else { return }
                viewport.wrappedValue.scrollAnchor = String(Double(offset))
            }
    }
}

extension View {
    func readingText() -> some View {
        font(Appearance.body)
            .lineSpacing(Appearance.leading)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: Appearance.measure, alignment: .leading)
            .frame(maxWidth: .infinity)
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
