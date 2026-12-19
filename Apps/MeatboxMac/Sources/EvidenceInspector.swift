import SwiftUI

extension View {
    func evidenceInspector(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> some View
    ) -> some View {
        sheet(isPresented: isPresented) {
            EvidenceInspector(content: content)
        }
    }
}

private struct EvidenceInspector<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(ReaderButton(link: true))
            }
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(Appearance.inset)
        .foregroundStyle(palette.text)
        .background(palette.well)
        #if os(macOS)
            .presentationSizing(.page)
        #else
            .presentationDetents([.large])
        #endif
    }
}

struct InspectableImage: View {
    let image: Image
    let label: String
    @State private var zoom: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        GeometryReader { geometry in
            let scale = max(1, zoom * magnification)
            ScrollView([.horizontal, .vertical]) {
                image.resizable().scaledToFit()
                    .frame(width: geometry.size.width * scale, height: geometry.size.height * scale)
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
