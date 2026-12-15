import MeatboxCore
import SwiftUI

struct ConversationLink: View {
    let request: DecisionRequest
    var prepare: () -> Bool = { true }
    var opened: () -> Void = {}
    @Environment(\.openURL) private var openURL
    @Environment(\.palette) private var palette
    @Environment(\.dynamicTypeSize) private var size
    @State private var failed: URL?

    var body: some View {
        if let url = InboxActionController.openSource(for: request) {
            let links = ThreadLinkResolver(url)
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    guard prepare() else { return }
                    failed = nil
                    open(links.openCandidates[...], copyURL: links.portableCopyURL)
                } label: {
                    Label("Talk it through", systemImage: "bubble.left.and.bubble.right")
                        .lineLimit(size.isAccessibilitySize ? nil : 1)
                        .frame(minHeight: Appearance.actionHeight - 8)
                }
                .buttonStyle(ReaderButton())
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.separator)
                        .allowsHitTesting(false)
                }
                if failed == links.portableCopyURL {
                    Button("Copy conversation link") { copy(links.portableCopyURL) }
                        .buttonStyle(ReaderButton(link: true))
                }
            }
        }
    }

    private func open(_ candidates: ArraySlice<URL>, copyURL: URL) {
        guard let next = candidates.first else {
            failed = copyURL
            return
        }
        openURL(next) { accepted in
            if accepted {
                opened()
            } else {
                open(candidates.dropFirst(), copyURL: copyURL)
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
            Button("Copy conversation link", systemImage: "bubble.left") {
                copy(ThreadLinkResolver(url).portableCopyURL)
            }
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
    var conversation: ConversationLink?
    var draft = false
    @Environment(\.palette) private var palette

    var body: some View {
        let copy = request.presentation
        VStack(alignment: .leading, spacing: 12) {
            ProjectLine(request: request, draft: draft)
            SourceLinksSection(sources: copy.sources)
            VStack(alignment: .leading, spacing: 6) {
                Text(copy.question).font(Appearance.question).lineSpacing(2)
                    .accessibilityAddTraits(.isHeader).textSelection(.enabled)
                ForEach(request.overview, id: \.self) { line in
                    Text(verbatim: line).font(Appearance.effect).foregroundStyle(palette.detail)
                }
                conversation
            }
            if let change = request.revision.changeSummary {
                Label(change, systemImage: "arrow.triangle.2.circlepath")
            }
            if request.backgroundText != nil || copy.legacyContext != nil {
                DisclosureGroup("Background") {
                    VStack(alignment: .leading, spacing: 8) {
                        if let context = request.backgroundText {
                            Text(verbatim: context)
                        }
                        if let waits = copy.legacyContext {
                            Text(verbatim: waits).foregroundStyle(palette.detail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .foregroundStyle(palette.text)
                .tint(palette.detail)
            }
            DecisionContextCard(copy: copy)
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
