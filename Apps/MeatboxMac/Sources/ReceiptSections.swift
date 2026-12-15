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
                        Button { select(option.id) } label: { row(option) }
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
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if select != nil {
                Image(systemName: option.selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(option.selected ? Color.meatbox : palette.metadata)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                OptionTitle(label: option.label, recommended: option.recommended)
                if option.effect != option.label {
                    Text(option.effect).font(Appearance.effect).foregroundStyle(palette.detail)
                }
                if let estimate = option.estimate {
                    Text(estimate).font(.footnote).foregroundStyle(palette.detail)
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
