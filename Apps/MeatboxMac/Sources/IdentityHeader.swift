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
                Task {
                    if await links.open(with: { openURL($0, completion: $1) }) {
                        opened()
                    } else {
                        unavailable(links.portableCopyURL)
                    }
                }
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

    private func unavailable(_ copyURL: URL) {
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
    var receipt = false
    @Environment(\.palette) private var palette

    var body: some View {
        let copy = request.presentation
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(copy.question).font(Appearance.question).lineSpacing(2)
                    .accessibilityAddTraits(.isHeader).textSelection(.enabled)
                ForEach(request.overview, id: \.self) { line in
                    Text(verbatim: line).font(Appearance.effect).foregroundStyle(palette.detail)
                        .lineLimit(request.generatedLead ? 2 : nil)
                }
            }
            if !receipt {
                DecisionTerms(request: request)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DecisionTerms: View {
    let request: DecisionRequest

    var body: some View {
        let copy = request.presentation
        let changed = request.revision.changeSummary != nil
        let consequences = copy.ifWrong != nil || copy.toUndo != nil
        if changed || consequences || !copy.sources.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                SourceLinksSection(sources: copy.sources)
                if let change = request.revision.changeSummary {
                    Label(change, systemImage: "arrow.triangle.2.circlepath")
                }
                DecisionContextCard(copy: copy)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#if os(macOS)
    struct FullRowDisclosureStyle: DisclosureGroupStyle {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        func makeBody(configuration: Configuration) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    configuration.isExpanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.tint)
                            .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                            .frame(width: 12)
                            .accessibilityHidden(true)
                        configuration.label
                    }
                    .frame(maxWidth: .infinity, minHeight: Appearance.target, alignment: .leading)
                    .contentShape(Rectangle())
                    .textSelection(.disabled)
                }
                .buttonStyle(.plain)
                .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
                if configuration.isExpanded {
                    configuration.content.padding(.leading, 20)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut, value: configuration.isExpanded)
        }
    }
#endif

extension View {
    func fullRowDisclosure() -> some View {
        #if os(macOS)
            disclosureGroupStyle(FullRowDisclosureStyle())
        #else
            self
        #endif
    }
}

struct DecisionBackground: View {
    let request: DecisionRequest
    @Environment(\.palette) private var palette

    var body: some View {
        let copy = request.presentation
        if request.backgroundText != nil || copy.legacyContext != nil {
            DisclosureGroup("Background") {
                VStack(alignment: .leading, spacing: 8) {
                    if let context = request.backgroundText {
                        BackgroundCopy(source: context)
                    }
                    if let waits = copy.legacyContext {
                        BackgroundCopy(source: waits).foregroundStyle(palette.detail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            }
            .fullRowDisclosure()
            .foregroundStyle(palette.text)
            .tint(palette.detail)
        }
    }
}

private struct BackgroundCopy: View {
    let source: String

    var body: some View {
        let blocks = (try? BackgroundBlock.blocks(in: source)) ?? [.paragraph([.text(source)])]
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.indices, id: \.self) { index in
                block(blocks[index])
            }
        }
        .readingText(alignment: .leading)
    }

    @ViewBuilder private func block(_ block: BackgroundBlock) -> some View {
        switch block {
        case let .heading(level, runs):
            let font = Appearance.headings[min(level, 3) - 1]
            inline(runs, font: font).font(font)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHeading(.init(rawValue: UInt(level)) ?? .unspecified)
        case let .paragraph(runs):
            inline(runs)
        case let .listItem(marker, depth, runs):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker).monospacedDigit().accessibilityHidden(marker == "•")
                inline(runs)
            }.padding(.leading, CGFloat(16 * depth))
        }
    }
}

private func inline(_ runs: [BackgroundRun], font: Font = Appearance.body) -> Text {
    var result = AttributedString()
    for run in runs {
        switch run {
        case let .text(text):
            result += AttributedString(text)
        case let .code(text):
            result += styled(text, font.monospaced())
        case let .strong(text):
            result += styled(text, font.bold())
        case let .emphasis(text):
            result += styled(text, font.italic())
        }
    }
    return Text(result)
}

private func styled(_ text: String, _ font: Font) -> AttributedString {
    var span = AttributedString(text)
    span.font = font
    return span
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
