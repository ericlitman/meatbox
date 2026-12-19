import MeatboxCore
import SwiftUI
@preconcurrency import WebKit

struct IOSIsolatedWebBriefView: View {
    let policy: WebBriefPolicy
    let attachments: [Attachment]
    let accept: (WebBridgeProposal) -> Void
    let askBack: (() -> Void)?
    let continueOnMac: () -> Void

    var body: some View {
        GeometryReader { geometry in
            if policy.needsDesktop(availableWidth: geometry.size.width) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Full brief available on Mac").font(Appearance.section)
                        if let summary = policy.metadata?.mobileSummary {
                            Text(verbatim: summary).readingText()
                        }
                        Button("Continue on Mac", action: continueOnMac)
                        if let askBack {
                            Button("Ask back", action: askBack)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
            } else {
                BriefContent(policy: policy, attachments: attachments, accept: accept)
                    .id(policy)
            }
        }
    }
}

private struct BriefContent: View {
    let policy: WebBriefPolicy
    let attachments: [Attachment]
    let accept: (WebBridgeProposal) -> Void
    @State private var pending: WebBridgeProposal?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading) {
            if let pending, case let .pinLabel(attachment, point, label) = pending {
                ScrollView {
                    VStack(alignment: .leading) {
                        if let item = attachments.first(where: { $0.id == attachment }) {
                            let name = item.displayLabel
                            Text("Suggested pin · \(name)")
                        }
                        Text("(\(point.horizontal), \(point.vertical))")
                        Text(verbatim: label)
                        Button("Use pin label") {
                            accept(pending)
                            self.pending = nil
                        }
                        Button("Dismiss") { self.pending = nil }
                    }
                }
            }
            if failed {
                Text("Brief unavailable")
            } else {
                BriefWebView(policy: policy, propose: { proposal in
                    switch proposal {
                    case .focus: accept(proposal)
                    case .pinLabel: pending = proposal
                    }
                }, failure: { failed = true })
            }
        }
    }
}

private struct BriefWebView: UIViewRepresentable {
    let policy: WebBriefPolicy
    let propose: (WebBridgeProposal) -> Void
    let failure: () -> Void

    @Environment(\.palette) private var palette

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(context.coordinator, forURLScheme: WebBriefPolicy.scheme)
        config.userContentController.addUserScript(WKUserScript(
            source: BriefStyle.injectionScript(for: palette.tokens),
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
        switch policy.mode {
        case .legacyStatic:
            config.defaultWebpagePreferences.allowsContentJavaScript = false
        case .declared:
            config.userContentController.add(context.coordinator, name: WebBriefPolicy.channel)
            config.userContentController.addUserScript(WKUserScript(
                source: WebBriefPolicy.networkLockdown,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
        }
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsLinkPreview = false
        context.coordinator.start(webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let changed = context.coordinator.tokens != palette.tokens
        context.coordinator.view = self
        if changed {
            context.coordinator.tokens = palette.tokens
            context.coordinator.applyTheme(webView)
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebBriefPolicy.channel
        )
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var view: BriefWebView
        var tokens: DesignTokens
        private var active = Set<ObjectIdentifier>()
        private var loading: Task<Void, Never>?

        init(_ view: BriefWebView) {
            self.view = view
            tokens = view.palette.tokens
        }

        func start(_ webView: WKWebView) {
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

        func stop() {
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
            applyTheme(webView)
        }

        func applyTheme(_ webView: WKWebView) {
            webView.evaluateJavaScript(BriefStyle.updateScript(for: tokens),
                                       in: nil, in: .defaultClient, completionHandler: nil)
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
        guard loading != nil, message.name == WebBriefPolicy.channel,
              message.frameInfo.isMainFrame, view.policy.allows(message.frameInfo.request.url),
              let proposal = view.policy.validator?.validate(message.body)
        else { return }
        view.propose(proposal)
    }
}
