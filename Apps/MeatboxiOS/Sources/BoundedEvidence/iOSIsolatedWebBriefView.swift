import MeatboxCore
import SwiftUI
@preconcurrency import WebKit

struct IOSIsolatedWebBriefView: View {
    let policy: WebBriefPolicy
    let attachments: [Attachment]
    let blind: Bool
    let opening: Int?
    let context: WebBridgeProposal?
    let accept: (WebBridgeProposal) -> Void
    let expand: ((Int?) -> Void)?
    @Environment(\.palette) private var palette
    @State private var pending: WebBridgeProposal?
    @State private var failed = false
    @State private var solo = BriefImageSolo()
    @State private var overflow = OverflowState()
    @State private var previewSize = CGSize.zero

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let expand {
                page
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { previewSize = $0 }
                    .overlay(alignment: .bottom) {
                        if overflow.vertical {
                            LinearGradient(colors: [.clear, palette.well],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: Appearance.inset)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if overflow.horizontal {
                            LinearGradient(colors: [.clear, palette.well],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: Appearance.inset)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityHidden(true)
                    .contentShape(Rectangle())
                    .onTapGesture { point in
                        Task { await expand(solo.hit(point)) }
                    }
            } else {
                if let context {
                    Label(context.summary, systemImage: "scope")
                        .font(Appearance.metadata).lineLimit(2)
                        .padding(.horizontal, Appearance.inset).padding(.vertical, 8)
                    ReaderDivider()
                }
                if let pending, case let .pinLabel(attachment, point, label) = pending {
                    let details = VStack(alignment: .leading, spacing: 4) {
                        if let item = attachments.first(where: { $0.id == attachment }) {
                            Text("Suggested pin · \(item.displayLabel)")
                        }
                        Text("(\(point.horizontal), \(point.vertical))")
                        Text(verbatim: label)
                    }
                    .font(Appearance.metadata)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    ViewThatFits(in: .vertical) {
                        details
                        ScrollView { details }.frame(maxHeight: 140)
                    }
                    .frame(maxHeight: 140, alignment: .top)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Appearance.inset).padding(.top, 8)
                    HStack {
                        Button("Use pin label") {
                            accept(pending)
                            self.pending = nil
                        }
                        Button("Dismiss") { self.pending = nil }
                    }
                    .buttonStyle(ReaderButton(link: true))
                    .padding(.horizontal, Appearance.inset)
                    ReaderDivider()
                }
                page.modifier(BriefImageStage(solo: solo, blind: blind))
                    .ignoresSafeArea(.container, edges: .bottom)
            }
        }
        .background(palette.well)
    }

    @ViewBuilder private var page: some View {
        if failed {
            Text("Brief unavailable")
        } else {
            BriefWebView(policy: policy, interactive: expand == nil, solo: solo,
                         alone: solo.image != nil, opening: opening, previewSize: previewSize,
                         overflow: $overflow, propose: { proposal in
                             switch proposal {
                             case .focus: accept(proposal)
                             case .pinLabel: pending = proposal
                             }
                         }, failure: {
                             solo.close()
                             failed = true
                         })
                         .id(policy)
        }
    }
}

private struct OverflowState: Equatable {
    var vertical = false
    var horizontal = false
}

private struct BriefWebView: UIViewRepresentable {
    private static let readyChannel = "meatboxBriefReady"

    let policy: WebBriefPolicy
    let interactive: Bool
    let solo: BriefImageSolo
    let alone: Bool
    let opening: Int?
    let previewSize: CGSize
    @Binding var overflow: OverflowState
    let propose: (WebBridgeProposal) -> Void
    let failure: () -> Void

    @Environment(\.palette) private var palette

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    private func configuration(for coordinator: Coordinator) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.ignoresViewportScaleLimits = interactive
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(coordinator, forURLScheme: WebBriefPolicy.scheme)
        config.userContentController.add(coordinator, contentWorld: .defaultClient,
                                         name: Self.readyChannel)
        config.userContentController.addUserScript(WKUserScript(
            source: """
            try { if (!document.querySelector('meta[name="viewport" i]')) {
                const meta = document.createElement('meta'); meta.name = 'viewport';
                meta.content = 'width=device-width, initial-scale=1';
                (document.head || document.documentElement)?.append(meta);
              }
              \(BriefStyle.injectionScript(for: palette.tokens))
            } finally { window.webkit.messageHandlers.\(Self.readyChannel).postMessage(true) }
            """,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
        config.userContentController.addUserScript(WKUserScript(
            source: WebBriefPolicy.imageRendering,
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient
        ))
        switch policy.mode {
        case .legacyStatic:
            config.defaultWebpagePreferences.allowsContentJavaScript = false
        case .declared:
            if interactive {
                config.userContentController.add(coordinator, name: WebBriefPolicy.channel)
            }
            config.userContentController.addUserScript(WKUserScript(
                source: WebBriefPolicy.networkLockdown,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
        }
        return config
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(
            frame: .zero, configuration: configuration(for: context.coordinator)
        )
        webView.isOpaque = true
        webView.alpha = 0
        setBackground(webView)
        webView.isUserInteractionEnabled = interactive
        let scroll = webView.scrollView
        scroll.isScrollEnabled = interactive
        scroll.bounces = interactive
        scroll.alwaysBounceVertical = interactive
        scroll.alwaysBounceHorizontal = false
        scroll.showsVerticalScrollIndicator = interactive
        scroll.showsHorizontalScrollIndicator = interactive
        scroll.pinchGestureRecognizer?.isEnabled = interactive
        scroll.contentInsetAdjustmentBehavior = interactive ? .automatic : .never
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsLinkPreview = false
        solo.attach(to: webView)
        context.coordinator.start(webView)
        return webView
    }

    private func setBackground(_ webView: WKWebView) {
        let color = UIColor(palette.well)
        webView.backgroundColor = color
        webView.scrollView.backgroundColor = color
        webView.underPageBackgroundColor = color
        solo.backdrop = palette.tokens.card
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let changed = context.coordinator.tokens != palette.tokens
        if context.coordinator.view.previewSize != previewSize {
            context.coordinator.measure(webView.scrollView)
        }
        context.coordinator.view = self
        webView.scrollView.isScrollEnabled = interactive && !alone
        webView.scrollView.pinchGestureRecognizer?.isEnabled = interactive && !alone
        if changed {
            setBackground(webView)
            context.coordinator.tokens = palette.tokens
            context.coordinator.applyTheme(webView)
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebBriefPolicy.channel
        )
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: readyChannel, contentWorld: .defaultClient
        )
        coordinator.view.solo.detach()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var view: BriefWebView
        var tokens: DesignTokens
        private var active = Set<ObjectIdentifier>()
        private var observation: NSKeyValueObservation?
        private var loading: Task<Void, Never>?

        init(_ view: BriefWebView) {
            self.view = view
            tokens = view.palette.tokens
        }

        func start(_ webView: WKWebView) {
            if !view.interactive {
                let scroll = webView.scrollView
                observation = scroll
                    .observe(\.contentSize, options: [.new]) { [weak self] view, _ in
                        self?.measure(view)
                    }
            }
            loading = Task { [weak webView] in
                do {
                    let rules = try await WKContentRuleListStore.default().compileContentRuleList(
                        forIdentifier: "BriefExternalSchemes",
                        encodedContentRuleList: WebBriefPolicy.rules
                    )
                    guard !Task.isCancelled, let webView else { return }
                    guard let rules else { throw URLError(.cannotDecodeContentData) }
                    webView.configuration.userContentController.add(rules)
                    webView.load(URLRequest(url: view.policy.url))
                } catch {
                    if !Task.isCancelled {
                        view.failure()
                    }
                }
            }
        }

        nonisolated func measure(_ scroll: UIScrollView) {
            Task { @MainActor [weak self, weak scroll] in
                guard let self, observation != nil, let scroll else { return }
                let size = scroll.contentSize
                let overflow = OverflowState(vertical: size.height > scroll.bounds.height + 2,
                                             horizontal: size.width > scroll.bounds.width + 2)
                if view.overflow != overflow {
                    view.overflow = overflow
                }
            }
        }

        func stop() {
            observation?.invalidate()
            observation = nil
            loading?.cancel()
            loading = nil
            active.removeAll()
        }

        func webView(
            _: WKWebView, decidePolicyFor action: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard loading != nil, action.targetFrame?.isMainFrame == true,
                  view.policy.allows(action.request.url) else { return .cancel }
            return .allow
        }

        func webView(
            _: WKWebView, createWebViewWith _: WKWebViewConfiguration,
            for _: WKNavigationAction, windowFeatures _: WKWindowFeatures
        ) -> WKWebView? {
            nil
        }

        func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
            reveal(webView)
            view.solo.open(view.opening)
        }

        private func reveal(_ webView: WKWebView) {
            applyTheme(webView) { [weak self, weak webView] in
                guard let self, loading != nil, let webView else { return }
                if webView.alpha < 1 {
                    webView.alpha = 1
                }
                if !view.interactive {
                    measure(webView.scrollView)
                }
            }
        }

        func applyTheme(_ webView: WKWebView, completion: (() -> Void)? = nil) {
            webView.evaluateJavaScript(BriefStyle.updateScript(for: tokens),
                                       in: nil, in: .defaultClient) { _ in completion?() }
        }

        func webView(_: WKWebView, didFail _: WKNavigation!, withError error: any Error) {
            fail(error)
        }

        func webView(
            _: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: any Error
        ) {
            fail(error)
        }

        func webViewWebContentProcessDidTerminate(_: WKWebView) {
            fail(nil)
        }

        private func fail(_ error: (any Error)?) {
            guard loading != nil, (error as? URLError)?.code != .cancelled else { return }
            view.failure()
        }
    }
}

extension BriefWebView.Coordinator: WKURLSchemeHandler, WKScriptMessageHandler {
    func webView(_: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        guard loading != nil else { return }
        active.insert(id)
        defer { active.remove(id) }
        guard let url = task.request.url, let resource = view.policy.resource(for: url),
              let response = HTTPURLResponse(url: url, statusCode: 200,
                                             httpVersion: nil,
                                             headerFields: resource.headers)
        else {
            if active.contains(id) {
                task.didFailWithError(URLError(.unsupportedURL))
            }
            return
        }
        if active.contains(id) {
            task.didReceive(response)
        }
        if active.contains(id) {
            task.didReceive(resource.data)
        }
        if active.contains(id) {
            task.didFinish()
        }
    }

    func webView(_: WKWebView, stop task: any WKURLSchemeTask) {
        active.remove(ObjectIdentifier(task))
    }

    func userContentController(
        _: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        guard loading != nil, message.frameInfo.isMainFrame,
              view.policy.allows(message.frameInfo.request.url)
        else { return }
        if message.world === WKContentWorld.defaultClient {
            guard message.name == BriefWebView.readyChannel, let webView = message.webView
            else { return }
            reveal(webView)
            return
        }
        guard message.world === WKContentWorld.page,
              message.name == WebBriefPolicy.channel,
              let proposal = view.policy.validator?.validate(message.body)
        else { return }
        view.solo.proposalArrived()
        view.propose(proposal)
    }
}
