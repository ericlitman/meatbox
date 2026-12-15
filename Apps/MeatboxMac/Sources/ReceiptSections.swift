import MeatboxCore
import SwiftUI

extension View {
    func optionSurface() -> some View {
        background(Appearance.well)
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
    }

    func sectionLabelStyle() -> some View {
        font(.footnote.weight(.semibold)).foregroundStyle(Appearance.detail)
            .accessibilityAddTraits(.isHeader)
    }
}

struct RecommendedTag: View {
    var body: some View {
        Text("Recommended").font(.caption.weight(.medium)).foregroundStyle(Appearance.detail)
            .padding(.horizontal, 7).padding(.vertical, 3).background(.quaternary, in: Capsule())
    }
}

enum ReplyStrings {
    static let custom = "Custom reply"
    static func include(_ scope: String) -> String {
        "Also include \(scope)"
    }

    static func unchanged(_ request: DecisionRequest) -> String {
        if case .choice = request.interaction {
            return "Choose a different option to update"
        }
        return "Edit your answer to update"
    }
}

struct OptionsGroup: View {
    let options: [RequestDetailPresentation.Option]
    var local = false
    var select: ((Int) -> Void)?
    @Environment(\.palette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Options").sectionLabelStyle()
            VStack(spacing: 0) {
                ForEach(options.indices, id: \.self) { index in
                    if index > 0 {
                        ReaderDivider().padding(.leading, 16)
                    }
                    let option = options[index]
                    if let select {
                        Button { select(index) } label: { row(option) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(option.selected ? .isSelected : [])
                    } else {
                        row(option)
                    }
                }
            }
            .optionSurface()
        }
    }

    private func row(_ option: RequestDetailPresentation.Option) -> some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) :
            AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            if select != nil {
                Image(systemName: option.selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(option.selected ? Color.meatbox : palette.metadata)
                    .accessibilityHidden(true)
            }
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.label).font(Appearance.effect.weight(.semibold))
                    Text(option.effect).font(Appearance.effect).foregroundStyle(palette.detail)
                    if let estimate = option.estimate, !estimate.isEmpty {
                        Text(estimate).font(.footnote).foregroundStyle(Appearance.detail)
                            .monospacedDigit()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if option.recommended || (select == nil && option.selected) {
                    VStack(alignment: .trailing, spacing: 6) {
                        if option.recommended {
                            RecommendedTag()
                        }
                        if select == nil, option.selected {
                            Label(local ? "Selected on this device" : "Your choice",
                                  systemImage: "checkmark.circle.fill")
                                .font(Appearance.metadata).foregroundStyle(Color.meatbox)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .contentShape(Rectangle())
        .background(option.selected ? palette.selection : .clear)
        .accessibilityElement(children: .combine)
    }
}

struct ReceiptScreenshot: View {
    let digest: ContentDigest
    let drafts: DraftFileStore
    let transport: HTTPInboxTransport?
    @State private var image: Image?
    @State private var attempt = 0
    @State private var failed = false
    @State private var expanded = false

    var body: some View {
        Group {
            if let image {
                Button {
                    expanded.toggle()
                } label: {
                    image.resizable().scaledToFit()
                }
                .accessibilityLabel("Inspect screenshot")
                .sheet(isPresented: $expanded) {
                    ScrollView([.horizontal, .vertical]) { image }
                    Button("Done") { expanded = false }.padding()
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
            let data: Data? = if let local {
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
