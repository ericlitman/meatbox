import MeatboxCore
import SwiftUI
@preconcurrency import WebKit

extension EnvironmentValues {
    @Entry var heavyAttachmentsReady = true
    @Entry var attachmentRefreshes = 0
}

private struct BriefLoad: Equatable {
    let request: DecisionRequest
    let item: Attachment
    let attempt: Int
}

struct BriefEvidence: View {
    let request: DecisionRequest
    let item: Attachment
    let files: AttachmentStore?
    @Environment(\.attachmentRefreshes) private var refreshes
    @Environment(\.inspectingEvidence) private var inspecting
    @Environment(\.dismiss) private var dismiss
    @State private var policy: WebBriefPolicy?
    @State private var failed = false
    @State private var context: WebBridgeProposal?
    @State private var expanded = false
    @State private var opening: Int?
    @State private var retries = 0
    #if os(iOS)
        @Environment(\.briefContexts) private var contexts
        @State private var tooLarge = false

        private var accepted: Binding<WebBridgeProposal?> {
            contexts?[item.contentKey] ?? $context
        }
    #endif

    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady

    var body: some View {
        if heavyAttachmentsReady {
            content
        } else {
            EvidenceLoading(item: item, blind: request.blinded)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(macOS)
                if let context {
                    Label(context.summary, systemImage: "scope")
                }
            #endif
            if let policy {
                EvidencePreview(item: item, blind: request.blinded, expanded: $expanded) {
                    viewer(policy, inspecting: false)
                } inspector: {
                    viewer(policy, inspecting: true)
                }
                #if os(iOS)
                    if let context = accepted.wrappedValue, !inspecting {
                        Label(context.summary, systemImage: "scope")
                            .font(Appearance.metadata).lineLimit(2)
                            .padding(.horizontal, Appearance.inset).padding(.vertical, 8)
                    }
                #endif
            } else if failed {
                EvidenceProblem(item: item, blind: request.blinded, message: "Brief unavailable") {
                    retries += 1
                }
            } else if case let .missing(reason) = item.availability {
                EvidenceProblem(item: item, blind: request.blinded,
                                message: request.blinded ? "Missing evidence" : reason.reason)
            } else {
                #if os(iOS)
                    if tooLarge {
                        EvidenceProblem(item: item, blind: request.blinded,
                                        message: "Brief exceeds the 8 MiB limit.")
                    } else {
                        EvidenceLoading(item: item, blind: request.blinded)
                    }
                #else
                    EvidenceLoading(item: item, blind: request.blinded)
                #endif
            }
        }
        .onChange(of: expanded) {
            if !expanded {
                opening = nil
            }
        }
        .task(id: BriefLoad(request: request, item: item, attempt: retries)) { await load() }
        .onChange(of: refreshes) {
            if failed {
                retries += 1
            }
        }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        expanded = false
        context = nil
        failed = false
        policy = nil
        #if os(iOS)
            tooLarge = false
        #endif
        guard case .present = item.availability else { return }
        #if os(iOS)
            let limit = WebBriefPolicy.mobileByteLimit
        #else
            let limit = UInt64.max
        #endif
        do {
            guard let files else { throw InboxError.invalidMedia }
            let loaded = try await files.brief(for: item, request: request, byteLimit: limit)
            guard !Task.isCancelled else { return }
            policy = loaded
        } catch {
            guard !Task.isCancelled else { return }
            #if os(iOS)
                if case WebBriefPolicy.Failure.tooLarge = error {
                    tooLarge = true
                    return
                }
            #endif
            failed = true
        }
    }

    private func viewer(_ policy: WebBriefPolicy, inspecting isInspector: Bool) -> some View {
        let attachments = request.blinded ? [] : request.evidence.attachments
        let expand: ((Int?) -> Void)? = isInspector ? nil : { index in
            opening = index
            expanded = true
        }
        #if os(macOS)
            return MacIsolatedWebBriefView(policy: policy, attachments: attachments,
                                           blind: request.blinded,
                                           opening: isInspector ? opening : nil,
                                           accept: { context = $0 }, expand: expand, unwind: {
                                               if inspecting {
                                                   dismiss()
                                               } else if expanded {
                                                   expanded = false
                                               } else {
                                                   NSApp.keyWindow?.makeFirstResponder(nil)
                                               }
                                           })
        #else
            return IOSIsolatedWebBriefView(policy: policy, attachments: attachments,
                                           blind: request.blinded,
                                           opening: isInspector ? opening : nil,
                                           context: accepted.wrappedValue,
                                           accept: { accepted.wrappedValue = $0 },
                                           expand: expand)
        #endif
    }
}

@MainActor @Observable
final class BriefImageSolo: NSObject, WKScriptMessageHandler {
    private(set) var image: BriefImage?
    @ObservationIgnored var expand: ((Int?) -> Void)?
    @ObservationIgnored var backdrop = 0
    @ObservationIgnored private weak var webView: WKWebView?
    @ObservationIgnored private var proposed = false

    func attach(to webView: WKWebView) {
        self.webView = webView
        let controller = webView.configuration.userContentController
        controller.add(self, contentWorld: .defaultClient, name: BriefImageScript.channel)
        controller.addUserScript(WKUserScript(
            source: BriefImageScript.source,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
    }

    func detach() {
        webView?.configuration.userContentController.removeScriptMessageHandler(
            forName: BriefImageScript.channel, contentWorld: .defaultClient
        )
    }

    func proposalArrived() {
        proposed = true
    }

    func userContentController(
        _: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        switch BriefImageMessage(message.body) {
        case .clickStart: proposed = false
        case let .image(index) where !proposed:
            if let expand {
                expand(index)
            } else {
                open(index)
            }
        default: break
        }
    }

    func hit(_ point: CGPoint) async -> Int? {
        await run(BriefImageScript.hit, ["x": point.x, "y": point.y]) as? Int
    }

    func open(_ index: Int?) {
        guard let index else { return }
        Task {
            image = await BriefImage(run(BriefImageScript.present, [
                "index": index, "backdrop": String(format: "#%06X", backdrop),
            ]))
        }
    }

    func place(_ mapper: SourceCoordinateMapper) {
        send(BriefImageScript.place, [
            "x": mapper.imageOrigin.horizontal, "y": mapper.imageOrigin.vertical,
            "width": mapper.imageSize.width,
        ])
    }

    func close() {
        image = nil
        send(BriefImageScript.close, [:])
    }

    private func run(_ script: String, _ arguments: [String: Any]) async -> Any? {
        try? await webView?.callAsyncJavaScript(script, arguments: arguments,
                                                contentWorld: .defaultClient)
    }

    private func send(_ script: String, _ arguments: [String: Any]) {
        webView?.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient)
    }
}

struct BriefImageStage: ViewModifier {
    let solo: BriefImageSolo
    let blind: Bool
    @Environment(\.inspectorChrome) private var chrome
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        content
            .overlay {
                if let image = solo.image, let zoom = chrome?.zoom {
                    GeometryReader { geometry in
                        let mapper = zoom.mapper(
                            sourceSize: image.source, viewport: geometry.size,
                            displayScale: displayScale
                        )
                        if let mapper {
                            Color.clear.contentShape(Rectangle())
                                .accessibilityElement()
                                .accessibilityLabel(name(image))
                                .accessibilityAddTraits(.isImage)
                                .modifier(ZoomPan(zoom: zoom, mapper: mapper,
                                                  viewport: geometry.size))
                                .modifier(ZoomGestures(zoom: zoom))
                                .onChange(of: mapper, initial: true) { solo.place(mapper) }
                        }
                    }
                    .ignoresSafeArea()
                }
            }
            .onChange(of: solo.image) { _, image in
                chrome?.reset()
                guard let image else { return }
                chrome?.showsZoom = true
                chrome?.back = .init(label: image.count > 1 ? "All images" : "Back",
                                     title: name(image), action: solo.close)
            }
    }

    private func name(_ image: BriefImage) -> String {
        blind ? "Image" : image.name
    }
}
