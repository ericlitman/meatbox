import AVFoundation
import MeatboxCore
import SwiftUI

@MainActor final class EvidencePlayers {
    var byKey: [String: MediaPlayerController] = [:]
    #if os(macOS)
        var system: [String: AVPlayer] = [:]
    #endif
    var inspecting = false

    func pause() {
        byKey.values.forEach { $0.rest() }
        #if os(macOS)
            system.values.forEach { $0.pause() }
        #endif
    }

    deinit {
        if !byKey.isEmpty {
            Task { @MainActor [byKey] in byKey.values.forEach { $0.stop() } }
        }
        #if os(macOS)
            if !system.isEmpty {
                Task { @MainActor [system] in system.values.forEach { $0.pause() } }
            }
        #endif
    }
}

extension EnvironmentValues {
    @Entry var evidencePlayers: EvidencePlayers?
    @Entry var inspectorChrome: EvidenceInspectorChrome?
}

@MainActor @Observable
final class EvidenceInspectorChrome {
    struct BackAction {
        let label: String
        let title: String
        let action: () -> Void
    }

    let zoom = ImageZoom()
    var showsZoom = false
    var back: BackAction?

    func reset() {
        zoom.reset()
        showsZoom = false
        back = nil
    }
}

extension View {
    func evidencePlayback(_ players: EvidencePlayers) -> some View {
        environment(\.evidencePlayers, players).onDisappear {
            if !players.inspecting {
                players.pause()
            }
        }
    }

    func evidenceInspector(
        isPresented: Binding<Bool>, item: Attachment? = nil, blind: Bool = false,
        title: String = "", @ViewBuilder content: @escaping () -> some View
    ) -> some View {
        modifier(EvidencePresentation(isPresented: isPresented, item: item, blind: blind,
                                      title: title, inspector: content))
    }
}

extension View {
    func opensImage(
        _ label: String, source: InspectableImage.Source, item: Attachment? = nil
    ) -> some View {
        modifier(OpenableImage(label: label, source: source, item: item))
    }
}

private struct OpenableImage: ViewModifier {
    let label: String
    let source: InspectableImage.Source
    let item: Attachment?
    @State private var expanded = false

    func body(content: Content) -> some View {
        content.opensImage(label) { expanded = true }
            .evidenceInspector(isPresented: $expanded, item: item, title: label) {
                InspectableImage(source: source, label: label)
            }
    }
}

private struct EvidencePresentation<Inspector: View>: ViewModifier {
    @Binding var isPresented: Bool
    let item: Attachment?
    let blind: Bool
    let title: String
    let inspector: () -> Inspector
    @Environment(\.evidenceSelection) private var selection
    @Environment(\.evidencePlayers) private var players

    #if os(iOS)
        private var coversScreen: Bool {
            guard let item else { return true }
            return (selection?.items ?? [item]).contains(where: \.isVisual)
        }
    #endif

    func body(content: Content) -> some View {
        presentation(content).onChange(of: isPresented) {
            if isPresented {
                players?.inspecting = true
            }
        }
    }

    @ViewBuilder private func presentation(_ content: Content) -> some View {
        let view = EvidenceInspector(item: item, blind: blind, title: title, content: inspector)
            .environment(\.isEnabled, true)
        #if os(macOS)
            content.sheet(isPresented: $isPresented) { view }
        #else
            if coversScreen {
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
    let title: String
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette
    @Environment(\.evidenceSelection) private var selection
    @Environment(\.evidencePlayers) private var players
    @State private var chosen: Int?
    @State private var chrome = EvidenceInspectorChrome()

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
                if let back = chrome.back {
                    Button(back.label, systemImage: "chevron.left", action: back.action)
                        .buttonStyle(ReaderButton(link: true)).fixedSize()
                        .keyboardShortcut(.cancelAction)
                    Text(verbatim: back.title).font(Appearance.section).lineLimit(1)
                    Spacer()
                } else if let current {
                    EvidenceHeading(item: current, blind: blind)
                        .environment(\.evidenceSelection, localSelection)
                } else {
                    Text(verbatim: title).font(Appearance.section).lineLimit(1)
                    Spacer()
                }
                if chrome.showsZoom {
                    ZoomControls(zoom: chrome.zoom).fixedSize()
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(chrome.back == nil ? .cancelAction : nil)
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
            .environment(\.inspectorChrome, chrome)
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
            players?.inspecting = false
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
        let index = Binding(get: { chosen ?? selection.index.wrappedValue }, set: { next in
            guard next != chosen ?? selection.index.wrappedValue else { return }
            players?.pause()
            chosen = next
            chrome.reset()
        })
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
    enum Source: Sendable {
        case data(Data), file(URL), media(PresentMedia, AttachmentStore)
    }

    private struct Opened {
        let picture: Image
        let size: PixelSize
        let hasSourcePixels: Bool
    }

    let source: Source
    let label: String
    @Environment(\.inspectorChrome) private var chrome
    @Environment(\.displayScale) private var displayScale
    @State private var image: Opened?
    @State private var failed = false

    var body: some View {
        GeometryReader { geometry in
            if let image, let zoom = chrome?.zoom, let mapper = zoom.mapper(
                sourceSize: image.size, viewport: geometry.size, displayScale: displayScale,
                hasSourcePixels: image.hasSourcePixels
            ) {
                image.picture.resizable().interpolation(.high)
                    .frame(width: mapper.imageSize.width, height: mapper.imageSize.height)
                    .offset(x: mapper.imageOrigin.horizontal, y: mapper.imageOrigin.vertical)
                    .frame(width: geometry.size.width, height: geometry.size.height,
                           alignment: .topLeading)
                    .clipped()
                    .contentShape(Rectangle())
                    .accessibilityLabel(label)
                    .modifier(ZoomPan(zoom: zoom, mapper: mapper, viewport: geometry.size))
                    .modifier(ZoomGestures(zoom: zoom))
                    .overlay(alignment: .bottomLeading) {
                        if zoom.actualPixels, !image.hasSourcePixels {
                            MissingPixelsLabel()
                        }
                    }
            } else if failed {
                ContentUnavailableView("Image unavailable", systemImage: "photo")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            image = await load()
            failed = image == nil
            chrome?.showsZoom = !failed
        }
    }

    private func load() async -> Opened? {
        if let image = try? await VerifiedImage.load(source) {
            return Opened(
                picture: Image(image.pixels, scale: 1, orientation: .up, label: Text(label)),
                size: image.orientedSize, hasSourcePixels: image.hasSourcePixels
            )
        }
        #if os(macOS)
            let data: Data? = switch source {
            case let .data(data): data
            case let .file(file): try? Data(contentsOf: file)
            case let .media(media, files): try? await files.data(for: media)
            }
            return data.flatMap { NSImage(data: $0) }.map { image in
                Opened(picture: Image(nsImage: image),
                       size: PixelSize(width: image.size.width, height: image.size.height),
                       hasSourcePixels: true)
            }
        #else
            return nil
        #endif
    }
}
