import MeatboxCore
import SwiftUI

struct ConversationLink: View {
    let request: DecisionRequest
    var prepare: () -> Bool = { true }
    var opened: () -> Void = {}
    @Environment(\.openURL) private var openURL
    @State private var failed: URL?

    var body: some View {
        if let url = InboxActionController.openSource(for: request) {
            Button {
                guard prepare() else { return }
                openURL(url) { accepted in
                    if accepted {
                        opened()
                    } else {
                        failed = url
                    }
                }
            } label: {
                Label("Talk it through", systemImage: "arrow.up.right")
            }.buttonStyle(ReaderButton(link: true))
            if failed == url {
                Button("Copy conversation link") { copy(url) }
            }
        }
    }
}

private func copy(_ url: URL) {
    #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    #else
        UIPasteboard.general.url = url
    #endif
}

struct RequestLinks: View {
    let request: DecisionRequest

    var body: some View {
        if let url = try? InboxActionController.copyLink(for: request) {
            Button("Copy request link", systemImage: "link") { copy(url) }
        }
        if let url = InboxActionController.openSource(for: request) {
            Button("Copy conversation link", systemImage: "bubble.left") { copy(url) }
        }
    }
}

#if os(iOS)
    struct ProjectTitle: ViewModifier {
        let request: DecisionRequest
        @State private var hidden = false

        func body(content: Content) -> some View {
            content
                .onScrollGeometryChange(for: Bool.self) {
                    $0.contentOffset.y + $0.contentInsets.top > 64
                } action: { _, value in hidden = value }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        if hidden {
                            Text(request.presentation.projectDisplay).font(.headline)
                        }
                    }
                }
        }
    }
#endif

struct IdentityHeader: View {
    let request: DecisionRequest
    let conversation: ConversationLink
    var draft = false
    var showDirection = true
    @Environment(\.palette) private var palette

    var body: some View {
        let copy = request.presentation
        VStack(alignment: .leading, spacing: 12) {
            ProjectLine(request: request, draft: draft)
            VStack(alignment: .leading, spacing: 6) {
                Text(copy.question).font(Appearance.question).lineSpacing(2)
                    .accessibilityAddTraits(.isHeader).textSelection(.enabled)
                if let lead = copy.lead, lead != copy.question {
                    Text(lead).font(Appearance.effect).foregroundStyle(palette.detail)
                }
                if let summary = copy.summary, summary != copy.question, summary != copy.lead {
                    Text(summary).font(Appearance.effect).foregroundStyle(palette.detail)
                }
                conversation
            }
            let disclosure = PermissionReviewModel.directionDisclosure(for: request)
            if showDirection, let disclosure {
                Label(disclosure, systemImage: "info.circle").font(.footnote)
                    .foregroundStyle(palette.detail)
            }
            if let change = request.revision.changeSummary {
                Label(change, systemImage: "arrow.triangle.2.circlepath")
            }
            if let context = copy.context {
                DisclosureGroup("Background") { Text(context).textSelection(.enabled) }
            }
            if let waits = copy.whatWaits, waits != copy.question {
                LabeledContent("Waiting on", value: waits)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct ProjectLine: View {
    let request: DecisionRequest
    var draft = false
    @Environment(\.palette) private var palette

    var body: some View {
        let mark = ProjectMark(id: request.identity.projectId,
                               name: request.presentation.projectDisplay)
        HStack(spacing: 12) {
            ProjectBadge(mark: mark).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(mark.name).font(Appearance.section)
                HStack(spacing: 8) {
                    Text(request.revision.receivedAt.date.inboxTimestamp)
                        .font(Appearance.metadata).monospacedDigit()
                        .foregroundStyle(palette.metadata)
                    if draft {
                        Label("Draft on this device", systemImage: "icloud.slash")
                            .font(Appearance.metadata).foregroundStyle(palette.metadata)
                    }
                }
            }
        }
    }
}
