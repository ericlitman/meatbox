import AVFoundation
import MeatboxCore
import SwiftUI

@MainActor final class EvidencePlayers {
    var byKey: [String: AVPlayer] = [:]
}

extension EnvironmentValues {
    @Entry var evidencePlayers: EvidencePlayers?
}

extension View {
    func evidenceInspector(
        isPresented: Binding<Bool>, item: Attachment? = nil, blind: Bool = false,
        @ViewBuilder content: @escaping () -> some View
    ) -> some View {
        modifier(EvidencePresentation(isPresented: isPresented, item: item, blind: blind,
                                      inspector: content))
    }
}

private struct EvidencePresentation<Inspector: View>: ViewModifier {
    @Binding var isPresented: Bool
    let item: Attachment?
    let blind: Bool
    let inspector: () -> Inspector
    @Environment(\.evidenceSelection) private var selection

    func body(content: Content) -> some View {
        let view = EvidenceInspector(item: item, blind: blind, content: inspector)
        #if os(macOS)
            content.sheet(isPresented: $isPresented) { view }
        #else
            if item?.isHTML == true || selection?.items.contains(where: \.isHTML) == true {
                content.fullScreenCover(isPresented: $isPresented) { view }
            } else {
                content.sheet(isPresented: $isPresented) { view.presentationDetents([.large]) }
            }
        #endif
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
        #if os(macOS)
            let spacing: CGFloat = 12
        #else
            let spacing: CGFloat = 0
        #endif
        VStack(spacing: spacing) {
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
                #if os(iOS)
                    .fixedSize()
                #endif
            }
            #if os(iOS)
            .padding(.horizontal, Appearance.inset).padding(.vertical, 8)
            #endif
            ReaderDivider()
            Group {
                if let selection, let current, current.id != item?.id {
                    selection.render(current).id(current.contentKey)
                } else {
                    content()
                }
            }
            .environment(\.inspectingEvidence, true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(iOS)
                .padding(current?.isHTML == true ? 0 : Appearance.inset)
            #endif
        }
        #if os(macOS)
        .padding(Appearance.inset)
        #endif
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
        .presentationBackground(palette.well)
        #endif
    }

    private var localSelection: EvidenceSelection? {
        guard let selection else { return nil }
        let index = Binding(get: { chosen ?? selection.index.wrappedValue }, set: { chosen = $0 })
        return EvidenceSelection(items: selection.items, index: index, render: selection.render)
    }

    #if os(macOS)
        private var inspectorSize: CGSize {
            DecisionCardPresentation.inspectorSize(
                minimumWidth: CGFloat(current?.webBrief?.minimumWidthPt ?? 0),
                visible: (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size
            )
        }
    #endif
}

struct InspectableImage: View {
    let image: Image
    let label: String
    @State private var zoom: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1
    private static let maximumZoom: CGFloat = 16

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geometry in
                let scale = bounded(zoom * magnification)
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
                    .onEnded { zoom = bounded(zoom * $0.magnification) })
            }
            HStack {
                Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom = max(1, zoom / 2) }
                    .disabled(zoom == 1)
                Button("Fit") { zoom = 1 }
                Button("Zoom in", systemImage: "plus.magnifyingglass") {
                    zoom = bounded(zoom * 2)
                }
                .disabled(zoom == Self.maximumZoom)
            }
            .buttonStyle(ReaderButton())
        }
    }

    private func bounded(_ zoom: CGFloat) -> CGFloat {
        min(max(1, zoom), Self.maximumZoom)
    }
}
