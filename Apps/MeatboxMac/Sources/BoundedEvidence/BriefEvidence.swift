import MeatboxCore
import SwiftUI

private struct BriefLoad: Equatable {
    let request: DecisionRequest
    let item: Attachment
}

struct BriefEvidence: View {
    let request: DecisionRequest
    let item: Attachment
    let files: AttachmentStore?
    var askBack: (() -> Void)?
    @Environment(\.briefHeight) private var height
    @State private var policy: WebBriefPolicy?
    @State private var failed = false
    @State private var context: WebBridgeProposal?
    @State private var expanded = false
    #if os(iOS)
        @State private var tooLarge = false
        @State private var handoff: String?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(request.blinded ? "Brief" : item.displayLabel).font(Appearance.section)
                if !request.blinded, let filename = item.detailFilename {
                    Menu("Details", systemImage: "info.circle") {
                        Text(verbatim: filename)
                    }.labelStyle(.iconOnly)
                }
                Spacer()
                if policy != nil {
                    Button("Expand", systemImage: "arrow.up.left.and.arrow.down.right") {
                        expanded = true
                    }
                    .buttonStyle(ReaderButton())
                }
            }
            if let context {
                Label(context.summary, systemImage: "scope")
            }
            #if os(iOS)
                if let handoff {
                    Label(handoff, systemImage: "laptopcomputer")
                }
                if tooLarge {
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
                ZStack {
                    if height > 0 {
                        viewer(policy)
                    } else {
                        Color.clear
                    }
                }
                .frame(height: height)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: ReaderMeasurements.self, value: .init(
                            previews: [proxy.frame(in: .named("readerContent"))]
                        ))
                    }
                }
                .sheet(isPresented: $expanded) {
                    VStack {
                        HStack {
                            Spacer()
                            Button("Done") { expanded = false }.keyboardShortcut(.cancelAction)
                        }
                        viewer(policy)
                    }
                    .padding()
                    #if os(macOS)
                        .presentationSizing(.page)
                    #endif
                }
            } else if failed {
                Label("Brief unavailable", systemImage: "exclamationmark.triangle")
            }
        }
        .task(id: BriefLoad(request: request, item: item)) { await load() }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        expanded = false
        context = nil
        failed = false
        policy = nil
        #if os(iOS)
            tooLarge = false
            handoff = nil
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

    private func viewer(_ policy: WebBriefPolicy) -> some View {
        let attachments = request.blinded ? [] : request.evidence.attachments
        #if os(macOS)
            return MacIsolatedWebBriefView(policy: policy, attachments: attachments,
                                           accept: { context = $0 }, unwind: {
                                               if expanded {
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
