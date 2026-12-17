import AppKit
import MeatboxCore
import SwiftUI
@preconcurrency import WebKit

struct MacIsolatedWebBriefView: View {
    let policy: WebBriefPolicy
    let attachments: [Attachment]
    let accept: (WebBridgeProposal) -> Void
    let unwind: () -> Void

    var body: some View {
        BriefContent(policy: policy, attachments: attachments, accept: accept, unwind: unwind)
            .id(policy)
    }
}

private struct BriefContent: View {
    let policy: WebBriefPolicy
    let attachments: [Attachment]
    let accept: (WebBridgeProposal) -> Void
    let unwind: () -> Void
    @State private var pending: WebBridgeProposal?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading) {
            if let pending, case let .pinLabel(attachment, point, label) = pending {
                ScrollView {
                    VStack(alignment: .leading) {
                        if let item = attachments.first(where: { $0.id == attachment }) {
                            let name = item.label ?? item.accessibleDescription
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
                BriefWebView(policy: policy, propose: { proposal in
                    switch proposal {
                    case .focus: accept(proposal)
                    case .pinLabel: pending = proposal
                    }
                }, failure: { failed = true }, escape: {
                    if pending == nil {
                        unwind()
                    } else {
                        pending = nil
                    }
                })
            }
        }
    }
}

private struct BriefWebView: NSViewRepresentable {
    let policy: WebBriefPolicy
    let propose: (WebBridgeProposal) -> Void
    let failure: () -> Void
    let escape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(context.coordinator, forURLScheme: WebBriefPolicy.scheme)
        config.userContentController.add(context.coordinator, name: WebBriefPolicy.channel)
        config.userContentController.addUserScript(WKUserScript(
            source: WebBriefPolicy.networkLockdown,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsLinkPreview = false
        context.coordinator.start(webView)
        return webView
    }

    func updateNSView(_: WKWebView, context: Context) {
        context.coordinator.view = self
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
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
        private var active = Set<ObjectIdentifier>()
        private var loading: Task<Void, Never>?
        private var monitor: Any?

        init(_ view: BriefWebView) {
            self.view = view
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
        guard view.policy.allows(task.request.url),
              let response = HTTPURLResponse(url: view.policy.url, statusCode: 200,
                                             httpVersion: nil,
                                             headerFields: view.policy.headers)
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
            task.didReceive(view.policy.html)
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
              let proposal = view.policy.validator.validate(message.body)
        else { return }
        view.propose(proposal)
    }
}

struct MacBriefEvidence: View {
    let request: DecisionRequest
    let item: Attachment
    let media: AttachmentStore
    @State private var policy: WebBriefPolicy?
    @State private var failed = false
    @State private var context: WebBridgeProposal?

    var body: some View {
        VStack(alignment: .leading) {
            Text(item.label ?? item.accessibleDescription).font(Appearance.section)
            if let context {
                Label(context.summary, systemImage: "scope")
            }
            if let policy {
                MacIsolatedWebBriefView(policy: policy, attachments: request.evidence.attachments,
                                        accept: { context = $0 }, unwind: {
                                            NSApp.keyWindow?.makeFirstResponder(nil)
                                        })
            } else if failed {
                Label("Brief unavailable", systemImage: "exclamationmark.triangle")
            } else {
                ProgressView()
            }
        }
        .task(id: item.contentKey) {
            policy = nil
            failed = false
            context = nil
            guard case let .present(content) = item.availability else {
                failed = true
                return
            }
            do {
                let file = try await media.file(for: content)
                policy = try WebBriefPolicy(request: request, attachmentId: item.id, file: file)
            } catch {
                failed = true
            }
        }
    }
}
