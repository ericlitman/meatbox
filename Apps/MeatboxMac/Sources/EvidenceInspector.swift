import MeatboxCore
import SwiftUI

extension View {
    func evidenceInspector(
        isPresented: Binding<Bool>, item: Attachment? = nil, blind: Bool = false,
        @ViewBuilder content: @escaping () -> some View
    ) -> some View {
        sheet(isPresented: isPresented) {
            EvidenceInspector(item: item, blind: blind, content: content)
        }
    }
}

private struct EvidenceInspector<Content: View>: View {
    let item: Attachment?
    let blind: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.evidenceSelection) private var selection
    @State private var chosen: Int?

    private var current: Attachment? {
        guard let selection, let chosen, selection.items.indices.contains(chosen) else {
            return item
        }
        return selection.items[chosen]
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                if let current {
                    EvidenceHeading(item: current, blind: blind)
                        .environment(\.evidenceSelection, localSelection)
                } else {
                    Text("Screenshot").font(Appearance.section)
                    Spacer()
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(ReaderButton(link: true))
            }
            ReaderDivider()
            Group {
                if let selection, let current, current.id != item?.id {
                    selection.render(current).id(current.contentKey)
                        .environment(\.inspectingEvidence, true)
                } else {
                    content()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(Appearance.inset)
        .foregroundStyle(palette.text)
        .background(palette.well)
        .onDisappear {
            if let chosen {
                selection?.index.wrappedValue = chosen
            }
        }
        #if os(macOS)
        .frame(width: inspectorSize.width, height: inspectorSize.height)
        .presentationSizing(.fitted)
        #else
        .presentationDetents([.large])
        #endif
    }

    private var localSelection: EvidenceSelection? {
        guard let selection else { return nil }
        let index = Binding(get: { chosen ?? selection.index.wrappedValue }, set: { chosen = $0 })
        return EvidenceSelection(items: selection.items, index: index, render: selection.render)
    }

    #if os(macOS)
        private var inspectorSize: CGSize {
            let minimum = CGFloat(current?.webBrief?.minimumWidthPt ?? 0)
            let ideal = CGSize(width: max(960, minimum + 64), height: 740)
            guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main else { return ideal }
            let visible = screen.visibleFrame.size
            return CGSize(width: min(visible.width * 0.82, ideal.width),
                          height: min(visible.height * 0.82, ideal.height))
        }
    #endif
}

struct InspectableImage: View {
    let image: Image
    let label: String
    @State private var zoom: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geometry in
                let scale = max(1, zoom * magnification)
                ScrollView([.horizontal, .vertical]) {
                    image.resizable().scaledToFit()
                        .frame(
                            width: geometry.size.width * scale,
                            height: geometry.size.height * scale
                        )
                        .accessibilityLabel(label)
                }
                .defaultScrollAnchor(.center)
                .simultaneousGesture(MagnifyGesture()
                    .updating($magnification) { value, state, _ in state = value.magnification }
                    .onEnded { zoom = max(1, zoom * $0.magnification) })
            }
            HStack {
                Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom = max(1, zoom / 2) }
                    .disabled(zoom == 1)
                Button("Fit") { zoom = 1 }
                Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom *= 2 }
            }
            .buttonStyle(ReaderButton())
        }
    }
}
