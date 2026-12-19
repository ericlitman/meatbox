import MeatboxCore
import SwiftUI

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
    var askBack: (() -> Void)?
    @Environment(\.attachmentRefreshes) private var refreshes
    @Environment(\.inspectingEvidence) private var inspecting
    @Environment(\.dismiss) private var dismiss
    @State private var policy: WebBriefPolicy?
    @State private var failed = false
    @State private var context: WebBridgeProposal?
    @State private var expanded = false
    @State private var retries = 0
    #if os(iOS)
        @State private var handoffRequired = false
        @State private var handoff: String?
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
            if let context {
                Label(context.summary, systemImage: "scope")
            }
            #if os(iOS)
                if let handoff {
                    Label(handoff, systemImage: "laptopcomputer")
                }
                if handoffRequired {
                    EvidenceHeading(item: item, blind: request.blinded)
                    Text("Full brief available on Mac").font(Appearance.section)
                    if let summary = item.webBrief?.mobileSummary {
                        Text(verbatim: summary).readingText()
                    }
                    Button("Continue on Mac", action: continueOnMac)
                    if let askBack {
                        Button("Ask back", action: askBack)
                    }
                }
            #endif
            if let policy {
                EvidencePreview(item: item, blind: request.blinded, expanded: $expanded) {
                    viewer(policy)
                } inspector: {
                    viewer(policy)
                }
            } else if failed {
                EvidenceProblem(item: item, blind: request.blinded, message: "Brief unavailable") {
                    retries += 1
                }
            } else if case let .missing(reason) = item.availability {
                EvidenceProblem(item: item, blind: request.blinded,
                                message: request.blinded ? "Missing evidence" : reason.reason)
            } else {
                #if os(iOS)
                    if !handoffRequired {
                        EvidenceLoading(item: item, blind: request.blinded)
                    }
                #else
                    EvidenceLoading(item: item, blind: request.blinded)
                #endif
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
            handoffRequired = false
            handoff = nil
        #endif
        guard case .present = item.availability else { return }
        #if os(iOS)
            if item.webBrief?.desktopPreferred == true {
                handoffRequired = true
                return
            }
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
                    handoffRequired = true
                    return
                }
            #endif
            failed = true
        }
    }

    private func viewer(_ policy: WebBriefPolicy) -> some View {
        let attachments = request.blinded ? [] : request.evidence.attachments
        #if os(macOS)
            return MacIsolatedWebBriefView(policy: policy, attachments: attachments,
                                           accept: { context = $0 }, unwind: {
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
                                           accept: { context = $0 }, askBack: askBack.map { ask in
                                               {
                                                   expanded = false
                                                   ask()
                                               }
                                           }, continueOnMac: continueOnMac)
        #endif
    }

    #if os(iOS)
        private func continueOnMac() {
            do {
                UIPasteboard.general.url = try InboxActionController.copyLink(for: request)
                handoff = "Link copied. Open it on your Mac."
            } catch {
                handoff = "Couldn’t create a link for this request."
            }
        }
    #endif
}
