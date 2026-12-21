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
    @Environment(\.attachmentRefreshes) private var refreshes
    @Environment(\.inspectingEvidence) private var inspecting
    @Environment(\.dismiss) private var dismiss
    @State private var policy: WebBriefPolicy?
    @State private var failed = false
    @State private var context: WebBridgeProposal?
    @State private var expanded = false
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
                                           context: accepted.wrappedValue,
                                           accept: { accepted.wrappedValue = $0 },
                                           expand: isInspector ? nil : { expanded = true })
        #endif
    }
}
