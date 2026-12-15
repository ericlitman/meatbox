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
    var problem = Color.red
}

extension EnvironmentValues {
    @Entry var palette = ReaderPalette()
    @Entry var readerHeight: CGFloat = 0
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
    var selected = false
    var row = false
    var link = false
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let fill = selected ? palette.selection : hovering && enabled ? palette.hover : Color.clear
        let shape = RoundedRectangle(cornerRadius: row ? 0 : 10, style: .continuous)
        #if os(macOS)
            let ink = Color(sRGB: enabled ? 0x1A1530 : 0x7E7E8A)
            let actionFill = Color(sRGB: enabled ? 0xB7A5FF : 0x1C1C22)
        #else
            let ink: Color = enabled ? (scheme == .dark ? .black : .white) :
                Color(sRGB: scheme == .dark ? 0x98989F : 0x59595F)
            let disabled = scheme == .light ? 0xE5E5EA :
                (palette.coloredStatus ? 0x1C1C22 : 0x1E1E24)
            let actionFill = enabled ? Color.meatbox : Color(sRGB: disabled)
        #endif
        let label = link ? Color.meatbox : palette.text
        configuration.label
            .font(primary ? Appearance.action : Appearance.section)
            .foregroundStyle(primary ? ink : enabled ? label : palette.metadata)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, row || link ? 0 : 12)
            .padding(.vertical, row ? 0 : 4)
            .frame(minWidth: Appearance.target,
                   minHeight: primary ? Appearance.actionHeight : Appearance.target)
            .background(primary ? actionFill : fill, in: shape)
            .contentShape(Rectangle())
            .animation(reduced ? nil : .easeOut(duration: 0.1), value: hovering)
            .onHover { hovering = $0 }
            .brightness(configuration.isPressed ? -0.12 : 0)
            .animation(reduced || configuration.isPressed ? nil : .easeOut(duration: 0.12),
                       value: configuration.isPressed)
    }
}

struct ChoiceLabel: View {
    let choice: Choice
    let selected: Bool
    let recommended: Bool
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.meatbox : palette.metadata)
                .contentTransition(.opacity)
                .animation(reduced ? nil : .easeOut(duration: 0.14), value: selected)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(choice.label).font(Appearance.section)
                Text(choice.effect).font(Appearance.effect).foregroundStyle(palette.detail)
                if let estimate = choice.nonBindingEstimate {
                    let terms = [estimate.priceRange, estimate.timeEstimate, estimate.tradeoff]
                    Text(terms.compactMap(\.self).joined(separator: " · "))
                        .font(Appearance.effect).foregroundStyle(palette.detail)
                }
            }
            if recommended {
                Spacer(minLength: 0)
                RecommendedTag()
            }
        }
        .lineSpacing(Appearance.leading)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StatusPill: View {
    let status: InboxStatus

    @Environment(\.palette) private var palette
    @Environment(\.colorSchemeContrast) private var contrast

    private var style: (symbol: String, color: Color) {
        if let delivery = status.unconfirmedDelivery {
            return (delivery.symbol, palette.metadata)
        }
        if status == .received {
            return ("checkmark.circle", palette.received)
        }
        if status == .conflict || status == .unavailable {
            return ("exclamationmark.triangle", palette.problem)
        }
        if status.section == .toAnswer {
            return ("exclamationmark.triangle", palette.attention)
        }
        return status.section == .waiting ? ("clock", palette.metadata)
            : ("archivebox", palette.metadata)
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
    @Environment(\.colorScheme) private var scheme
    private static let colors = [0x4979CC, 0x9B61BC, 0x209B75, 0x328DCD,
                                 0xB47915, 0xA35876, 0x168E99, 0xCE5863]

    var body: some View {
        let index = Int(mark.paletteIndex.magnitude % UInt(Self.colors.count))
        let color = Color(sRGB: Self.colors[index])
        Text(mark.initials)
            .font(Appearance.section)
            .lineLimit(1).minimumScaleFactor(0.5)
            .frame(width: Appearance.mark, height: Appearance.mark)
            .background(color.opacity(scheme == .dark ? 0.4 : 0.2),
                        in: .rect(cornerRadius: Appearance.radius))
            .accessibilityLabel(mark.name)
    }
}

extension AnswerPayload {
    var choiceId: String? {
        guard case let .choice(choice) = self else { return nil }
        return choice.selectedChoiceId
    }
}

struct ReaderScroll: ViewModifier {
    let viewport: Binding<DraftViewport>?
    @Environment(\.palette) private var palette
    @State private var position = ScrollPosition()
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.readerHeight, height)
        #if os(macOS)
            .scrollIndicators(palette.coloredStatus ? .hidden : .automatic)
        #endif
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .scrollPosition($position)
            .onChange(of: viewport != nil, initial: true) {
                if let saved = viewport?.wrappedValue.scrollAnchor, let offset = Double(saved) {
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
