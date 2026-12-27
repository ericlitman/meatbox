import MeatboxCore
import SwiftUI

typealias DeviceCheckEdit = (@escaping (inout DeviceCheckEngine) -> Void) -> Void

extension BuildCheckSpec {
    func heading(for item: BuildCheck, in request: DecisionRequest) -> String? {
        let question = request.presentation.question.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
        return checks.count == 1 && label.caseInsensitiveCompare(question) == .orderedSame ?
            nil : item.label
    }
}

struct BuildEntry: View {
    let engine: DeviceCheckEngine
    let writable: Bool
    let edit: DeviceCheckEdit
    @State private var choosing = false
    @Environment(\.palette) private var palette
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { header }
                VStack(alignment: .leading, spacing: 8) { header }
            }
            if !engine.observesRequiredBuild {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { mismatch }
                    VStack(alignment: .leading, spacing: 8) { mismatch }
                }
            }
            #if os(iOS)
                if let link = engine.spec.appLink {
                    Link(destination: link) {
                        Text("Open in TestFlight").multilineTextAlignment(.leading)
                    }
                    .frame(minHeight: Appearance.target)
                }
            #else
                if let link = engine.spec.appLink {
                    Button("Open Build") { NSWorkspace.shared.open(link) }
                }
            #endif
            ForEach(engine.previousLater, id: \.self) { build in
                Text("Unresolved checks from build \(build)")
            }
        }
        .sheet(isPresented: $choosing) { BuildNumberSheet(engine: engine, edit: edit) }
    }

    @ViewBuilder private var header: some View {
        Text(verbatim: "Build \(engine.observedBuild)")
            .font(Appearance.subject.weight(.semibold)).monospacedDigit()
            .foregroundStyle(palette.text)
            .frame(maxWidth: .infinity, alignment: .leading)
        if writable {
            Button("Different build") { choosing = true }.buttonStyle(ReaderButton())
        }
    }

    @ViewBuilder private var mismatch: some View {
        let required = engine.spec.requiredBuild
        let plain = !palette.coloredStatus || contrast == .increased
        Label {
            Text(verbatim: "Required \(required)").monospacedDigit()
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(palette.attention)
        }
        .font(Appearance.metadata)
        .foregroundStyle(plain ? palette.text : palette.attention)
        .frame(maxWidth: .infinity, alignment: .leading)
        if writable {
            Button { edit { $0.observe(required) } } label: {
                Text(verbatim: "Use \(required)")
            }
            .buttonStyle(ReaderButton())
        }
    }
}

private struct BuildNumberSheet: View {
    let engine: DeviceCheckEngine
    let edit: DeviceCheckEdit
    @State private var source: String
    @State private var draft: String
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    init(engine: DeviceCheckEngine, edit: @escaping DeviceCheckEdit) {
        self.engine = engine
        self.edit = edit
        _source = State(initialValue: engine.observedBuild)
        _draft = State(initialValue: engine.observedBuild)
    }

    private var target: String {
        engine.canonical(draft)
    }

    private var unusable: Bool {
        target.isEmpty || target.sameBytes(source)
    }

    private var hasResults: Bool {
        engine.hasRecordedResults(for: source)
    }

    private var collision: Bool {
        hasResults && !unusable && engine.hasRecordedResults(for: target)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Build number").font(Appearance.subject).accessibilityHidden(true)
            TextField("Build number", text: $draft)
            #if os(iOS)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            #endif
                .focused($focused)
                .draftField()
                .accessibilityLabel("Build number")
            if collision {
                Text(verbatim: "Build \(target) already has results")
                    .font(Appearance.metadata).foregroundStyle(palette.detail)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    cancel
                    Spacer(minLength: 0)
                    choices(width: nil)
                }
                VStack(alignment: .leading, spacing: 8) {
                    choices(width: .infinity)
                    cancel
                }
            }
        }
        .padding(Appearance.inset)
        .font(Appearance.body)
        .foregroundStyle(palette.text)
        #if os(iOS)
            .frame(maxHeight: .infinity, alignment: .top)
            .presentationDetents([.medium, .large])
            .presentationBackground(Color(sRGB: palette.tokens.background))
        #else
            .frame(width: 440)
            .background(Color(sRGB: palette.tokens.background))
        #endif
            .onAppear { focused = true }
    }

    private var cancel: some View {
        Button("Cancel") { dismiss() }
            .buttonStyle(ReaderButton(link: true)).keyboardShortcut(.cancelAction)
    }

    @ViewBuilder private func choices(width: CGFloat?) -> some View {
        let (source, draft) = (source, draft)
        if hasResults {
            choice("Test another build", primary: false, width: width) { $0.observe(draft) }
            choice("Correct build number", primary: true, width: width, blocked: collision) {
                $0.correct(source, to: draft)
            }
        } else {
            choice("Use", primary: true, width: width) { $0.observe(draft) }
        }
    }

    private func choice(
        _ title: String, primary: Bool, width: CGFloat?, blocked: Bool = false,
        change: @escaping (inout DeviceCheckEngine) -> Void
    ) -> some View {
        Button {
            edit(change)
            dismiss()
        } label: {
            Text(title).frame(maxWidth: width)
        }
        .buttonStyle(ReaderButton(primary: primary, height: Appearance.actionHeight))
        .disabled(unusable || blocked)
    }
}

struct BuildResultFields: View {
    let heading: String?
    let status: Binding<CheckStatus>
    let note: Binding<String>
    let enabled: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        if let heading {
            Text(verbatim: heading).font(Appearance.section)
        }
        CheckStatusControl(status: status)
            .disabled(!enabled)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(heading ?? "Result")
        TextField("Note", text: note,
                  prompt: Text("Note").foregroundStyle(palette.detail), axis: .vertical)
            .returnAddsLine()
            .draftField()
            .disabled(!enabled)
    }
}

private struct CheckStatusControl: View {
    @Binding var status: CheckStatus
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Appearance.radius, style: .continuous)
        let layout = size.isAccessibilitySize ?
            AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            segment("Pass", "checkmark", .pass, palette.received)
            segment("Fail", "xmark", .fail, palette.problem).overlay(alignment: edge) { divider }
            segment("Later", "clock", .later, palette.attention)
                .overlay(alignment: edge) { divider }
        }
        .background(palette.well)
        .clipShape(shape)
        .overlay { shape.strokeBorder(palette.controlBorder).allowsHitTesting(false) }
    }

    private var edge: Alignment {
        size.isAccessibilitySize ? .top : .leading
    }

    private var divider: some View {
        let stacked = size.isAccessibilitySize
        return Rectangle().fill(contrast == .increased ? palette.metadata : palette.separator)
            .frame(width: stacked ? nil : 1 / scale, height: stacked ? 1 / scale : nil)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func segment(
        _ title: String, _ symbol: String, _ value: CheckStatus, _ tint: Color
    ) -> some View {
        let selected = status == value
        return Button { status = selected ? .untouched : value } label: {
            Label(title, systemImage: symbol)
        }
        .buttonStyle(CheckSegment(tint: selected ? tint : nil))
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct CheckSegment: ButtonStyle {
    let tint: Color?
    @Environment(\.palette) private var palette
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let rest = enabled ? palette.text : palette.metadata
        configuration.label
            .font(Appearance.section)
            .foregroundStyle(contrast == .increased && tint != nil ? palette.text : tint ?? rest)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: Appearance.target)
            .background(tint?.opacity(0.16) ?? .clear)
            .contentShape(Rectangle())
            .brightness(configuration.isPressed ? -0.12 : 0)
    }
}

struct DispositionPicker: View {
    @Binding var disposition: Disposition?

    var body: some View {
        Picker("Disposition", selection: $disposition) {
            Text("Approve build").tag(Disposition.approved as Disposition?)
            Text("Request changes").tag(Disposition.needsChanges as Disposition?)
            Text("Reject build").tag(Disposition.rejected as Disposition?)
            Text("Later").tag(Disposition.later as Disposition?)
        }
    }
}
