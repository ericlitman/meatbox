import MeatboxCore
import SwiftUI

struct ConversationLink: View {
    let request: DecisionRequest
    #if os(macOS)
        let window: () -> NSWindow?
    #else
        @State private var failed: URL?
    #endif
    var prepare: () -> Bool = { true }
    var opened: () -> Void = {}
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        if let url = InboxActionController.openSource(for: request) {
            let links = ThreadLinkResolver(url)
            let launch = {
                guard prepare() else { return }
                open(links.openCandidates[...], copyURL: links.portableCopyURL)
            }
            ViewThatFits(in: .horizontal) {
                if !size.isAccessibilitySize {
                    Button(action: launch) {
                        Label("Talk it through", systemImage: "bubble.left.and.bubble.right")
                            .frame(minHeight: Appearance.actionHeight - 8)
                    }
                    .buttonStyle(ReaderButton())
                    .fixedSize()
                }
                Button(action: launch) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    #if os(iOS)
                        .resizable().scaledToFit().frame(width: Appearance.target / 2)
                    #endif
                }
                .buttonStyle(ReaderButton(square: true))
                .accessibilityLabel("Talk it through")
                #if os(macOS)
                    .help("Talk it through")
                #else
                    .accessibilityShowsLargeContentViewer { Text("Talk it through") }
                #endif
            }
            .layoutPriority(1)
            #if os(iOS)
                .alert("Couldn’t open the conversation", isPresented: Binding(
                    get: { failed != nil }, set: {
                        if !$0 {
                            failed = nil
                        }
                    }
                ), presenting: failed) { url in
                    Button("Copy link") { copy(url) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Copy the link to open the conversation manually.")
                }
            #endif
        }
    }

    private func open(_ candidates: ArraySlice<URL>, copyURL: URL) {
        guard let next = candidates.first else {
            #if os(macOS)
                guard let window = window() else {
                    NSSound.beep()
                    return
                }
                let alert = NSAlert()
                alert.messageText = "Couldn’t open the conversation"
                alert.informativeText = "Copy the link to open the conversation manually."
                alert.addButton(withTitle: "Copy link")
                alert.addButton(withTitle: "Cancel")
                alert.beginSheetModal(for: window) { response in
                    if response == .alertFirstButtonReturn {
                        copy(copyURL)
                    }
                }
            #else
                failed = copyURL
            #endif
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

struct IdentityHeader: View {
    let request: DecisionRequest
    @Environment(\.palette) private var palette

    var body: some View {
        let copy = request.presentation
        VStack(alignment: .leading, spacing: 12) {
            SourceLinksSection(sources: copy.sources)
            VStack(alignment: .leading, spacing: 6) {
                Text(copy.question).font(Appearance.question).lineSpacing(2)
                    .accessibilityAddTraits(.isHeader).textSelection(.enabled)
                ForEach(request.overview, id: \.self) { line in
                    Text(verbatim: line).font(Appearance.effect).foregroundStyle(palette.detail)
                        .lineLimit(request.generatedLead ? 2 : nil)
                }
            }
            if let change = request.revision.changeSummary {
                Label(change, systemImage: "arrow.triangle.2.circlepath")
            }
            if request.backgroundText != nil || copy.legacyContext != nil {
                DisclosureGroup("Background") {
                    VStack(alignment: .leading, spacing: 8) {
                        if let context = request.backgroundText {
                            backgroundCopy(context)
                        }
                        if let waits = copy.legacyContext {
                            backgroundCopy(waits).foregroundStyle(palette.detail)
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

private func backgroundCopy(_ source: String) -> Text {
    var result = AttributedString()
    let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
    for (index, line) in lines.enumerated() {
        if index > 0 {
            result += AttributedString("\n")
        }
        var rest = line
        if rest.hasPrefix("- ") || rest.hasPrefix("* ") {
            result += AttributedString("• ")
            rest = rest.dropFirst(2)
        }
        let inline = /`([^`]+)`|\*\*([^*]+)\*\*|\*([^*]+)\*/
        for match in rest.matches(of: inline) {
            result += AttributedString(String(rest[..<match.range.lowerBound]))
            if let code = match.1 {
                var span = AttributedString(String(code))
                span.font = Appearance.body.monospaced()
                result += span
            } else if let emphasis = match.2 ?? match.3 {
                var span = AttributedString(String(emphasis))
                span.font = match.2 != nil ? Appearance.body.bold() : Appearance.body.italic()
                result += span
            }
            rest = rest[match.range.upperBound...]
        }
        result += AttributedString(String(rest))
    }
    return Text(result)
}

struct ProjectLine: View {
    let request: DecisionRequest
    let draft: Bool
    let conversation: ConversationLink
    @Environment(\.palette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let mark = ProjectMark(id: request.identity.projectId,
                               name: request.presentation.projectDisplay)
        HStack(alignment: .top, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                if !size.isAccessibilitySize {
                    ProjectBadge(mark: mark).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: mark.name).font(Appearance.section)
                    metadata.font(Appearance.metadata).foregroundStyle(palette.metadata)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
            conversation
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, Appearance.inset)
        .padding(.top, size.isAccessibilitySize ? 6 : 8)
        .padding(.bottom, size.isAccessibilitySize ? 6 : 12)
    }

    @ViewBuilder private var metadata: some View {
        let timestamp = Text(request.revision.receivedAt.date.inboxTimestamp).monospacedDigit()
        if draft {
            let label = Label("Draft on this device", systemImage: "icloud.slash")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { timestamp; label }.fixedSize()
                HStack(spacing: 8) {
                    timestamp
                    Image(systemName: "icloud.slash").accessibilityLabel("Draft on this device")
                    #if os(macOS)
                        .help("Draft on this device")
                    #endif
                }.fixedSize()
                VStack(alignment: .leading, spacing: 2) { timestamp; label }
            }
        } else {
            timestamp
        }
    }
}
