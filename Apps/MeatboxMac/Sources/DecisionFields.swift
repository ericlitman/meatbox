import MeatboxCore
import SwiftUI

struct OptionalAddonsSection: View {
    let scopes: [String]
    let selection: (String) -> Binding<Bool>

    var body: some View {
        if !scopes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Add-ons").sectionLabelStyle()
                VStack(spacing: 0) {
                    ForEach(scopes.indices, id: \.self) { index in
                        if index > 0 {
                            ReaderDivider()
                        }
                        let scope = scopes[index]
                        Toggle(isOn: selection(scope)) {
                            Text(verbatim: scope).font(Appearance.effect)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch)
                        .frame(minHeight: Appearance.target)
                        .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 16)
                .optionSurface()
            }
        }
    }
}

struct NoteFocus: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct UnifiedNoteField: View {
    @Binding var text: String
    var spec: ChoiceSpec?
    var hint: String?
    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var scale

    var body: some View {
        let required = spec == nil || spec?.noteRequired == true
        let requirement = required ? "Required" : "Optional"
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Note").font(Appearance.section)
                Spacer()
                Text(requirement).font(Appearance.metadata).foregroundStyle(palette.detail)
            }
            .accessibilityHidden(true)
            if let hint {
                Text(verbatim: hint).font(Appearance.metadata).foregroundStyle(palette.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Note", text: $text, prompt: prompt, axis: .vertical)
                .returnAddsLine()
                .textFieldStyle(.plain)
                .font(Appearance.body)
                .focused($focused)
            #if os(macOS)
                .cardFocus(.note).id(MacCardFocus.note)
            #endif
                .lineLimit(3...)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
                .background(palette.well, in: shape)
                .overlay {
                    shape.strokeBorder(focused ? palette.accent : palette.controlBorder,
                                       lineWidth: focused ? 2 : 1 / scale)
                        .allowsHitTesting(false)
                }
                .contentShape(shape)
                .onTapGesture { focused = true }
                .accessibilityLabel("Note, \(requirement)")
        }
        #if os(iOS)
        .id("replyText")
        .preference(key: NoteFocus.self, value: focused)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focused {
                    Spacer()
                    Button("Done") { focused = false }
                }
            }
        }
        #endif
    }

    private var prompt: Text {
        let text: String = if let spec {
            if spec.noteRequired == true {
                spec.allowCustomResponse ?
                    "Explain your choice or write your own answer" : "Explain your choice"
            } else {
                spec.allowCustomResponse ? "Add a note or write your own answer" : "Add a note"
            }
        } else {
            "Write your response"
        }
        return Text(verbatim: text).foregroundColor(palette.detail)
    }
}

struct SourceLinksSection: View {
    let sources: [SourceReference]
    @Environment(\.palette) private var palette
    @State private var available: CGFloat = 0
    @State private var widths: [CGFloat] = []

    var body: some View {
        let ordered = sources.filter { $0.kind == .issue } + sources
            .filter { $0.kind == .pullRequest }
        if !ordered.isEmpty {
            let count = visibleCount(ordered.count)
            HStack(spacing: 8) {
                ForEach(0 ..< count, id: \.self) { index in
                    let source = ordered[index]
                    Menu { link(source) } label: { chip(source) }
                        .accessibilityLabel(title(source))
                        .help(title(source))
                }
                if count < ordered.count {
                    Menu {
                        ForEach(count ..< ordered.count, id: \.self) { index in
                            link(ordered[index])
                        }
                    } label: { more(ordered.count - count) }
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .foregroundStyle(palette.accent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
            .background {
                HStack {
                    ForEach(ordered.indices, id: \.self) { index in
                        chip(ordered[index]).reportSourceWidth()
                    }
                    more(ordered.count).reportSourceWidth()
                }
                .fixedSize().hidden()
                .onPreferenceChange(SourceWidths.self) { widths = $0 }
            }
        }
    }

    private func visibleCount(_ count: Int) -> Int {
        guard widths.count == count + 1 else { return 0 }
        var used: CGFloat = 0
        var visible = 0
        for index in 0 ..< count {
            used += widths[index] + (index == 0 ? 0 : 8)
            if used > available {
                break
            }
            if index == count - 1 || used + 8 + widths[count] <= available {
                visible = index + 1
            }
        }
        return visible
    }

    private func title(_ source: SourceReference) -> String {
        [source.label, source.title].compactMap(\.self).joined(separator: " · ")
    }

    private func link(_ source: SourceReference) -> some View {
        Link(destination: source.url.url) { Text(verbatim: title(source)) }
    }

    private func chip(_ source: SourceReference) -> some View {
        Label(source.label, systemImage: source.kind == .issue ?
            "circle.dashed" : "arrow.triangle.pull").sourcePill(palette)
    }

    private func more(_ count: Int) -> some View {
        Text("+\(count) more").monospacedDigit().sourcePill(palette)
    }
}

private struct SourceWidths: PreferenceKey {
    static let defaultValue: [CGFloat] = []
    static func reduce(value: inout [CGFloat], nextValue: () -> [CGFloat]) {
        value += nextValue()
    }
}

private extension View {
    func reportSourceWidth() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: SourceWidths.self, value: [proxy.size.width])
            }
        }
    }

    func sourcePill(_ palette: ReaderPalette) -> some View {
        font(Appearance.metadata).lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(palette.well, in: Capsule())
            .frame(minHeight: Appearance.target).contentShape(Rectangle())
    }
}

struct DecisionContextCard: View {
    let copy: Presentation
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.displayScale) private var scale
    @Environment(\.palette) private var palette
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var width
    #endif

    private var stacked: Bool {
        #if os(iOS)
            width == .compact || size.isAccessibilitySize
        #else
            false
        #endif
    }

    var body: some View {
        if copy.ifWrong != nil || copy.toUndo != nil {
            let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) :
                AnyLayout(HStackLayout(alignment: .top, spacing: 16))
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            layout {
                if let risk = copy.ifWrong {
                    section("If wrong", risk)
                }
                if copy.ifWrong != nil, copy.toUndo != nil {
                    if stacked {
                        ReaderDivider()
                    } else {
                        Divider()
                    }
                }
                if let undo = copy.toUndo {
                    section("To undo", undo)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .background(palette.well, in: shape)
            .overlay { shape.strokeBorder(palette.separator, lineWidth: 1 / scale) }
        }
    }

    private func section(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).textCase(.uppercase).font(Appearance.metadata.weight(.semibold))
                .tracking(0.4).foregroundStyle(palette.detail).accessibilityAddTraits(.isHeader)
            Text(verbatim: text).font(Appearance.effect).textSelection(.enabled)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct DecisionButtons: View {
    let correcting: Bool
    let enabled: Bool
    var hint: String?
    var commandToSend = true
    let cancel: () -> Void
    let send: () -> Void
    @Environment(\.palette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    @ViewBuilder private var validation: some View {
        if !enabled, let hint {
            Text(verbatim: hint).font(Appearance.metadata).foregroundStyle(palette.detail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(macOS)
                let inline = !size.isAccessibilitySize && !correcting
                if !inline {
                    validation
                }
            #else
                validation
            #endif
            let layout = size.isAccessibilitySize ?
                AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) :
                AnyLayout(HStackLayout(spacing: 12))
            layout {
                if correcting {
                    Button("Cancel", action: cancel).buttonStyle(ReaderButton(link: true))
                }
                #if os(macOS)
                    if inline {
                        validation
                    }
                    Spacer(minLength: 0)
                #endif
                let title = correcting ? "Update answer" : "Send"
                Button(action: send) {
                    #if os(iOS)
                        Text(title).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                    #else
                        HStack(spacing: 6) {
                            Text(title)
                            Text(commandToSend ? "⌘↩" : "↩")
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                    #endif
                }
                .buttonStyle(ReaderButton(primary: true))
                .disabled(!enabled)
                #if os(macOS)
                    .accessibilityLabel(title)
                    .cardFocusButton(.send, enabled: enabled)
                    .onKeyPress(.space, phases: .down) { _ in
                        send()
                        return .handled
                    }
                #endif
            }
        }
    }
}
