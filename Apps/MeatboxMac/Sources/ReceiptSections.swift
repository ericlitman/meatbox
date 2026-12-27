import MeatboxCore
import SwiftUI

private struct ReaderSurface: ViewModifier {
    let control: Bool
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content.background(palette.well).clipShape(shape)
            .overlay {
                shape.strokeBorder(control ? palette.controlBorder : palette.separator)
                    .allowsHitTesting(false)
            }
    }
}

private struct SectionLabel: ViewModifier {
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content.font(Appearance.section).foregroundStyle(palette.detail)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    func optionSurface() -> some View {
        modifier(ReaderSurface(control: false))
    }

    func insetOptionSurface() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(16).optionSurface()
    }

    func draftField() -> some View {
        textFieldStyle(.plain)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: Appearance.target, alignment: .leading)
            .modifier(ReaderSurface(control: true))
    }

    func returnAddsLine() -> some View {
        #if os(macOS)
            onKeyPress(keys: [.return, "\u{3}"]) { press in
                guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]),
                      let window = NSApp.keyWindow, !window.composing,
                      let field = window.firstResponder as? NSTextView else { return .ignored }
                field.insertNewlineIgnoringFieldEditor(nil)
                return .handled
            }
        #else
            self
        #endif
    }

    func sectionLabelStyle() -> some View {
        modifier(SectionLabel())
    }
}

struct SuggestedReplies: View {
    let steps: [String]
    @Binding var text: String

    var body: some View {
        if !steps.isEmpty {
            VStack(spacing: 0) {
                ForEach(steps, id: \.self) { step in
                    Button { text = step } label: {
                        Text(verbatim: step).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(ReaderButton(selected: text == step))
                }
            }
            .padding(4).optionSurface()
        }
    }
}

struct OptionTitle: View {
    let label: String
    let recommended: Bool

    var body: some View {
        let title = Text(verbatim: label).font(Appearance.effect.weight(.semibold))
        if recommended {
            let marker = Text(" · Recommended").font(Appearance.metadata)
                .foregroundColor(.meatbox)
            Text("\(title)\(marker)")
        } else {
            title
        }
    }
}

struct OptionsGroup: View {
    let options: [RequestDetailPresentation.Option]
    var local = false
    var select: ((String) -> Void)?
    @Environment(\.palette) private var palette

    private var sharedEstimate: String? {
        guard options.count > 1, let first = options.first?.estimate,
              !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              options.allSatisfy({ $0.estimate == first }) else { return nil }
        return first
    }

    var body: some View {
        let estimate = sharedEstimate
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(options.count > 4 ? "Options · \(options.count)" : "Options")
                    .sectionLabelStyle().monospacedDigit().fixedSize()
                if let estimate {
                    Spacer()
                    Text(verbatim: estimate).font(Appearance.metadata).monospacedDigit()
                        .foregroundStyle(palette.metadata).multilineTextAlignment(.trailing)
                }
            }
            VStack(spacing: 0) {
                ForEach(options.indices, id: \.self) { index in
                    if index > 0 {
                        ReaderDivider().padding(.leading, 16)
                    }
                    let option = options[index]
                    if let select {
                        Button { select(option.id) } label: { row(
                            option,
                            symbol: symbol(for: option, at: index),
                            showEstimate: estimate == nil
                        ) }
                        .buttonStyle(.plain)
                        #if os(macOS)
                            .cardFocus(.options)
                        #endif
                            .accessibilityAddTraits(option.selected ? .isSelected : [])
                    } else {
                        row(option, showEstimate: estimate == nil)
                    }
                }
            }
            .optionSurface()
        }
    }

    private func symbol(for option: RequestDetailPresentation.Option, at index: Int) -> String {
        if option.selected {
            return "checkmark.circle.fill"
        }
        #if os(macOS)
            if index < 9 {
                return "\(index + 1).circle"
            }
        #endif
        return "circle"
    }

    private func row(
        _ option: RequestDetailPresentation.Option, symbol: String? = nil, showEstimate: Bool
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if let symbol {
                Image(systemName: symbol)
                    .foregroundStyle(option.selected ? Color.meatbox : palette.metadata)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                OptionTitle(label: option.label, recommended: option.recommended)
                if option.effect != option.label {
                    Text(option.effect).font(Appearance.effect).foregroundStyle(palette.detail)
                }
                if showEstimate, let estimate = option.estimate {
                    Text(estimate).font(Appearance.metadata).foregroundStyle(palette.detail)
                        .monospacedDigit()
                }
                if select == nil, option.selected {
                    Label(local ? "Selected on this device" : "Your choice",
                          systemImage: "checkmark.circle.fill")
                        .font(Appearance.metadata).foregroundStyle(Color.meatbox)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(minHeight: Appearance.target)
        .contentShape(Rectangle())
        .background(option.selected ? palette.selection : .clear)
        .accessibilityElement(children: .combine)
    }
}

struct ReceiptScreenshot: View {
    let digest: ContentDigest
    let drafts: DraftFileStore
    let transport: HTTPInboxTransport?
    @State private var data: Data?
    @State private var image: Image?
    @State private var attempt = 0
    @State private var failed = false
    @State private var expanded = false

    var body: some View {
        Group {
            if let image, let data {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Expand screenshot", systemImage: "arrow.up.left.and.arrow.down.right") {
                        expanded = true
                    }
                    .buttonStyle(ReaderButton(link: true))
                    image.resizable().scaledToFit()
                        .frame(maxHeight: ReaderMeasurements.maximum)
                        .opensImage("Screenshot") { expanded = true }
                }
                .evidenceInspector(isPresented: $expanded, title: "Screenshot") {
                    InspectableImage(source: .data(data), label: "Screenshot")
                }
            } else if failed {
                Button("Retry screenshot") { attempt += 1 }
            } else {
                ProgressView("Loading screenshot")
            }
        }
        .task(id: attempt) {
            failed = false
            let local = try? drafts.screenshot(digest)
            data = if let local {
                local
            } else if let transport, transport.accountId == drafts.account.accountId {
                try? await transport.submittedScreenshot(digest)
            } else {
                nil
            }
            guard !Task.isCancelled else { return }
            #if os(macOS)
                image = data.flatMap { NSImage(data: $0) }.map { Image(nsImage: $0) }
            #else
                image = data.flatMap { UIImage(data: $0) }.map { Image(uiImage: $0) }
            #endif
            failed = image == nil
        }
    }
}

struct ReceiptFooterBar: View {
    let wide: Bool
    let canChange: Bool
    let retry: Bool
    let target: RequestId?
    let change: () -> Void
    let attempt: () -> Void
    let replace: (RequestId) -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        let hasAction = canChange || retry || target != nil
        if hasAction {
            #if os(macOS)
                HStack(spacing: 12) {
                    Spacer()
                    actions.buttonStyle(SecondaryAction(tinted: true))
                }
                .frame(maxWidth: wide ? .infinity : 780, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Appearance.inset).frame(height: 52)
                .background(palette.coloredStatus ? .black : Color(nsColor: .windowBackgroundColor))
                .overlay(alignment: .top) { ReaderDivider() }
            #else
                HStack(spacing: 12) {
                    actions.buttonStyle(ReaderButton(selected: true, tinted: true))
                }
                .padding(.horizontal, Appearance.inset).padding(.vertical, 8)
                .background(.bar)
                .overlay(alignment: .top) { ReaderDivider() }
            #endif
        }
    }

    @ViewBuilder private var actions: some View {
        if canChange {
            labelButton("Change answer", action: change)
        }
        if retry {
            labelButton("Retry replacement", action: attempt)
        } else if let target {
            labelButton("View replacement") { replace(target) }
        }
    }

    private func labelButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
            #if os(iOS)
                .frame(maxWidth: .infinity)
            #endif
        }
    }
}

struct StopWaitingButton: View {
    let store: InboxStore
    let request: DecisionRequest
    @State private var problem: String?

    var body: some View {
        let id = request.identity.requestId
        Button("Stop waiting") {
            Task {
                do {
                    try await store.perform { try await $0.stopWaiting(for: request) }
                    problem = nil
                } catch { problem = error.localizedDescription }
            }
        }
        .buttonStyle(ReaderButton(height: Appearance.target))
        .disabled(store.cache.journal.contains { $0.requestId == id })
        if let problem {
            Text(problem)
        }
    }
}
