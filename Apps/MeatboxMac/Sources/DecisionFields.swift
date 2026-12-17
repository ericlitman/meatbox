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
                .textFieldStyle(.plain)
                .font(Appearance.body)
                .focused($focused)
                .lineLimit(3...)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
                .background(palette.well, in: shape)
                .overlay {
                    shape.strokeBorder(focused ? Color.meatbox : palette.separator,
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

    var body: some View {
        let ordered = sources.filter { $0.kind == .issue } + sources
            .filter { $0.kind == .pullRequest }
        if !ordered.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(ordered.indices, id: \.self) { index in
                    let source = ordered[index]
                    Link(destination: source.url.url) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            let issue = source.kind == .issue
                            Image(systemName: issue ? "circle.dashed" : "arrow.triangle.pull")
                                .frame(width: 18, alignment: .center)
                                .foregroundStyle(palette.metadata)
                                .accessibilityLabel(issue ? "Issue" : "Pull request")
                            let label = Text(verbatim: source.label)
                                .font(Appearance.effect.monospaced().weight(.semibold))
                                .foregroundColor(.meatbox)
                            if let title = source.title {
                                let detail = Text(verbatim: title).foregroundColor(palette.detail)
                                Text("\(label)  \(detail)")
                            } else {
                                label
                            }
                        }
                        .font(Appearance.effect)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(
                            maxWidth: .infinity,
                            minHeight: Appearance.target,
                            alignment: .leading
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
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
            .padding(16)
            .background(palette.well, in: shape)
            .overlay { shape.strokeBorder(palette.separator, lineWidth: 1 / scale) }
        }
    }

    private func section(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).textCase(.uppercase).sectionLabelStyle()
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
                Button(action: send) {
                    Text(correcting ? "Update answer" : "Send")
                        .fixedSize(horizontal: false, vertical: true)
                    #if os(iOS)
                        .frame(maxWidth: .infinity)
                    #else
                        .padding(.horizontal, 16)
                    #endif
                }
                .buttonStyle(ReaderButton(primary: true))
                .disabled(!enabled)
                #if os(macOS)
                    .help("Send answer (⌘↩)")
                #endif
            }
        }
    }
}
