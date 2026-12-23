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
    var launch: (() async throws -> URL)?
    @State private var launching = false
    @State private var launchError: String?
    var body: some View {
        if InboxActionController.openSource(for: request) != nil || launch != nil {
            HStack(spacing: 8) {
                if launching {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Opening conversation")
                }
                buttons
            }
            .disabled(launching)
            .task(id: launching) {
                guard launching, let launch else { return }
                let requestId = request.identity.requestId
                do {
                    let url = try await launch()
                    guard !Task.isCancelled, request.identity.requestId == requestId else { return }
                    await open(url)
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled, request.identity.requestId == requestId else { return }
                    launchError = message(for: error)
                }
                if !Task.isCancelled {
                    launching = false
                }
            }
            .onDisappear { launching = false }
            .onChange(of: request.identity.requestId) {
                launching = false
                launchError = nil
            }
            .alert("Couldn’t start the conversation", isPresented: Binding(
                get: { launchError != nil }, set: { _ in launchError = nil }
            ), presenting: launchError) { _ in
                Button("Retry", action: start)
                Button("Dismiss", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .layoutPriority(1)
            #if os(iOS)
                .alert("Couldn’t open the conversation", isPresented: Binding(
                    get: { failed != nil }, set: { _ in failed = nil }
                ), presenting: failed) { url in
                    Button("Copy link") { copy(url) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Copy the link to open the conversation manually.")
                }
            #endif
        }
    }

    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            if !size.isAccessibilitySize {
                Button(action: start) {
                    Label("Talk it through", systemImage: "bubble.left.and.bubble.right")
                        .frame(minHeight: Appearance.actionHeight - 8)
                }
                .buttonStyle(ReaderButton())
                .fixedSize()
            }
            Button(action: start) {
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
    }

    private func start() {
        guard !launching, prepare() else { return }
        if let url = InboxActionController.openSource(for: request) {
            Task { await open(url) }
        } else {
            launching = true
        }
    }

    private func open(_ url: URL) async {
        let links = ThreadLinkResolver(url)
        let success = await links.open(with: { openURL($0, completion: $1) })
        guard !Task.isCancelled else { return }
        if success {
            opened()
        } else {
            unavailable(links.portableCopyURL)
        }
    }

    private func message(for error: Error) -> String {
        let retry = "Check your connection and try again."
        guard case let InboxError.rejected(_, code) = error else { return retry }
        return switch code {
        case "t3_not_connected": "Connect T3 Code in Meatbox Settings on your Mac."
        case "t3_reconnect": "Reconnect T3 Code in Meatbox Settings on your Mac."
        case "t3_offline": "Open T3 Code on your Mac and try again."
        case "t3_unavailable": "Enable a model provider in T3 Code and try again."
        case "t3_project_ambiguous": "Link this Meatbox project to a single T3 Code project."
        case "t3_project_unavailable": "Reconnect this project in T3 Code."
        case "invalid_state": "Wait for this request to be published, then try again."
        case "forbidden": "Switch to an owner account to open a conversation."
        default: retry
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

func copy(_ url: URL) {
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

struct ProjectLine: View {
    let request: DecisionRequest
    let draft: DraftNotice?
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
        if let draft {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { timestamp; notice(draft) }.fixedSize()
                VStack(alignment: .leading, spacing: 2) { timestamp; notice(draft) }
            }
        } else {
            timestamp
        }
    }

    @ViewBuilder private func notice(_ draft: DraftNotice) -> some View {
        switch draft {
        case .unsynced: Label(draft.label, systemImage: "icloud.slash")
        case .attachmentsOnly: Text(draft.label)
        }
    }
}

private struct CardLinksModifier: ViewModifier {
    @Environment(\.openURL) private var parentOpenURL
    @State private var failed: URL?
    @State private var openTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard BackgroundRun.validAbsoluteURL(url) else { return .discarded }
                openTask?.cancel()
                let links = ThreadLinkResolver(url)
                openTask = Task { @MainActor in
                    let opened = await links.open(with: { parentOpenURL($0, completion: $1) })
                    guard !Task.isCancelled, !opened else { return }
                    failed = links.portableCopyURL
                }
                return .handled
            })
            .onDisappear {
                openTask?.cancel()
                openTask = nil
            }
        #if os(iOS)
            .alert("Couldn’t open the link", isPresented: Binding(
                get: { failed != nil }, set: { _ in failed = nil }
            ), presenting: failed) { url in
                Button("Copy link") { copy(url) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Copy the link to open it manually.")
            }
        #else
            .onChange(of: failed) { url in
                guard let url else { return }
                failed = nil
                let alert = NSAlert()
                alert.messageText = "Couldn’t open the link"
                alert.informativeText = "Copy the link to open it manually."
                alert.addButton(withTitle: "Copy link")
                alert.addButton(withTitle: "Cancel")
                guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
                    NSSound.beep()
                    return
                }
                alert.beginSheetModal(for: window) { response in
                    if response == .alertFirstButtonReturn {
                        copy(url)
                    }
                }
            }
        #endif
    }
}

extension View {
    func openCardLinks() -> some View {
        modifier(CardLinksModifier())
    }
}
