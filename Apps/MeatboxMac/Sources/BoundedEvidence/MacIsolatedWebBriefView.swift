import AppKit
import MeatboxCore
import SwiftUI
@preconcurrency import WebKit

struct MacIsolatedWebBriefView: View {
    let policy: WebBriefPolicy
    let attachments: [Attachment]
    let blind: Bool
    let opening: Int?
    let accept: (WebBridgeProposal) -> Void
    let expand: ((Int?) -> Void)?
    let unwind: () -> Void

    var body: some View {
        BriefContent(policy: policy, attachments: attachments, blind: blind, opening: opening,
                     accept: accept, expand: expand, unwind: unwind)
            .id(policy)
    }
}

private struct BriefContent: View {
    let policy: WebBriefPolicy
    let attachments: [Attachment]
    let blind: Bool
    let opening: Int?
    let accept: (WebBridgeProposal) -> Void
    let expand: ((Int?) -> Void)?
    let unwind: () -> Void
    @State private var pending: WebBridgeProposal?
    @State private var failed = false
    @State private var solo = BriefImageSolo()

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
                .focusable()
                .onKeyPress(.escape) {
                    self.pending = nil
                    return .handled
                }
            }
            if failed {
                Text("Brief unavailable")
            } else {
                BriefWebView(policy: policy, solo: solo, opening: opening, expand: expand,
                             propose: { proposal in
                                 switch proposal {
                                 case .focus: accept(proposal)
                                 case .pinLabel: pending = proposal
                                 }
                             }, failure: {
                                 solo.close()
                                 failed = true
                             }, escape: {
                                 if solo.image != nil {
                                     solo.close()
                                 } else if pending == nil {
                                     unwind()
                                 } else {
                                     pending = nil
                                 }
                             })
                             .modifier(BriefImageStage(solo: solo, blind: blind))
            }
        }
    }
}

private struct BriefWebView: NSViewRepresentable {
    let policy: WebBriefPolicy
    let solo: BriefImageSolo
    let opening: Int?
    let expand: ((Int?) -> Void)?
    let propose: (WebBridgeProposal) -> Void
    let failure: () -> Void
    let escape: () -> Void

    @Environment(\.palette) private var palette

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(context.coordinator, forURLScheme: WebBriefPolicy.scheme)
        config.userContentController.addUserScript(WKUserScript(
            source: BriefStyle.injectionScript(for: palette.tokens),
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
            config.userContentController.add(context.coordinator, name: WebBriefPolicy.channel)
            config.userContentController.addUserScript(WKUserScript(
                source: WebBriefPolicy.networkLockdown,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
        }
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsLinkPreview = false
        solo.expand = expand
        solo.backdrop = palette.tokens.card
        solo.attach(to: webView)
        context.coordinator.start(webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let changed = context.coordinator.tokens != palette.tokens
        context.coordinator.view = self
        if changed {
            context.coordinator.tokens = palette.tokens
            solo.backdrop = palette.tokens.card
            context.coordinator.applyTheme(webView)
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebBriefPolicy.channel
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
        private var loading: Task<Void, Never>?
        private var monitor: Any?

        init(_ view: BriefWebView) {
            self.view = view
            tokens = view.palette.tokens
        }

        func start(_ webView: WKWebView) {
            let handle: (NSEvent) -> NSEvent? = { [weak self, weak webView] event in
                guard let self, event.keyCode == 53, let webView, let window = webView.window,
                      event.window === window,
                      (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
                      (window.firstResponder as? NSView)?.isDescendant(of: webView) == true
                else { return event }
                if !event.isARepeat {
                    view.escape()
                }
                return nil
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handle)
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
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            monitor = nil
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
            view.solo.open(view.opening)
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
        view.solo.proposalArrived()
        view.propose(proposal)
    }
}
