import MeatboxCore
import SwiftUI

struct IOSRequestReaderView: View {
    private let notifications = NotificationCenter.default
    let store: InboxStore
    let request: DecisionRequest
    let files: AttachmentStore?
    let transport: HTTPInboxTransport?
    let allowLiveActivity: Bool
    @State var draft: ReaderDraft
    @State var session: DraftSession?
    @Binding var correcting: Bool
    let base: EventId?
    let retarget: (Bool) -> Void
    let advance: (AnswerDestination) -> Void
    @State var correction: DraftSession?
    @State var asking = false
    @State private var lifetime: ReaderLifetime?
    @State private var keyboard = false
    @State private var keyboardOpened = false
    @State private var noteFocused = false
    @State var sending = false
    @State var buildDisposition: Disposition?
    @State var buildMessage: String?
    @State private var snoozing = false
    @State private var expired = false
    @State private var refreshes = 0
    @State private var players = EvidencePlayers()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var size

    init(
        store: InboxStore, request: DecisionRequest, files: AttachmentStore?,
        transport: HTTPInboxTransport?, allowLiveActivity: Bool, correcting: Binding<Bool>,
        base: EventId?, retarget: @escaping (Bool) -> Void,
        advance: @escaping (AnswerDestination) -> Void
    ) {
        _correcting = correcting
        self.base = base
        self.retarget = retarget
        self.advance = advance
        let editing = correcting.wrappedValue
        _correction = State(initialValue: editing ? try? DraftSession(correcting: request) : nil)
        if editing, case let .buildCheck(answer) = request.recordedAnswer?.submission.answer {
            _buildDisposition = State(initialValue: answer.disposition)
        }
        self.store = store
        self.request = request
        self.files = files
        self.transport = transport
        self.allowLiveActivity = allowLiveActivity
        _draft = State(initialValue: ReaderDraft(
            store: store,
            request: request,
            correcting: editing
        ))
        let studies = switch request.interaction {
        case .rank, .rate, .buildCheck: true
        default: false
        }
        _session = State(initialValue: studies && !editing ? try? DraftSession(
            request: request, store: store.engine.drafts, sync: store.engine.draftSync
        ) : nil)
    }

    private var id: RequestId {
        request.identity.requestId
    }

    var kind: InteractionKind {
        InteractionKind(request.interaction)
    }

    private var pending: Bool {
        store.cache.journal.contains { $0.requestId == id }
    }

    private var supported: Bool {
        ContractCompatibility.checkWriteSupport(request).isEmpty
    }

    var replaced: [String]? {
        correcting ? base.flatMap { request.replacedAnswer(since: $0) } : nil
    }

    var editable: Bool {
        supported && !expired && !pending && kind != .artifact && replaced == nil &&
            (request.revision.state == .open || (correcting && kind != .permission))
    }

    var inline: Bool {
        size.isAccessibilitySize || (keyboard && kind != .choice && kind != .response)
    }

    private var showsFooter: Bool {
        editable && (!embeds || request.reviewsVisually || correcting
            || (kind == .buildCheck && session != nil))
    }

    var body: some View {
        let card = DecisionCardPresentation(request, comparing: embeds)
        let hasNotice = store.cache.conflicts[id] != nil || replaced != nil || draft.issue != nil
            || (correcting && pending)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    status
                    if supported, lifetime != nil {
                        VStack(alignment: .leading, spacing: 20) { details(card.evidence) }
                    } else if !supported {
                        Label("Update Meatbox to review this request.",
                              systemImage: "arrow.up.circle")
                    }
                    if inline, showsFooter {
                        footer.tracking(0).lineSpacing(0)
                    }
                    DecisionBackground(request: request)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Appearance.inset).padding(.vertical, 16)
                .readerTypography(scheme)
                .readerContent()
                .evidencePlayback(players)
            }
            .modifier(ReaderScroll(
                viewport: lifetime != nil && request.reviewsVisually ? draft.position : nil,
                restore: !hasNotice, prioritize: card.prioritizesEvidence
            ))
            .safeAreaPadding(.bottom, inline && showsFooter ? Appearance.inset : 0)
            .onPreferenceChange(NoteFocus.self) { focused in
                noteFocused = focused
                if focused {
                    proxy.scrollTo("replyText", anchor: .bottom)
                }
            }
            .onReceive(notifications.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                if noteFocused, keyboardOpened {
                    UIApplication.shared.sendAction(
                        #selector(UITextView.revealCaret), to: nil, from: nil, for: nil
                    )
                } else if noteFocused {
                    proxy.scrollTo("replyText", anchor: .bottom)
                }
                keyboardOpened = true
            }
            .onReceive(notifications.publisher(for: UITextView.textDidChangeNotification)) { edit in
                if noteFocused, let note = edit.object as? UITextView, note.isFirstResponder {
                    note.revealCaret()
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !inline, showsFooter {
                footer
            }
        }
        .toolbar {
            if keyboard {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Hide keyboard", systemImage: "keyboard.chevron.compact.down") {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil, from: nil, for: nil
                        )
                    }
                    .tint(.primary)
                }
            }
            ToolbarItem(placement: .topBarTrailing) { menu }
        }
        .refreshable {
            try? await store.refresh()
            reload()
            refreshes += 1
        }
        .environment(\.attachmentRefreshes, refreshes)
        .onAppear {
            if lifetime == nil {
                draft.load()
                lifetime = ReaderLifetime(draft)
            }
        }
        .onReceive(notifications.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboard = true
        }
        .onReceive(notifications.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboard = false
            keyboardOpened = false
        }
        .task(id: request.revision.expiresAt) {
            guard let expiry = request.revision.expiresAt else { return }
            let remaining = expiry.date.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            if !Task.isCancelled {
                expired = true
            }
        }
        .onChange(of: store.cache.cursor) { reload() }
        .onChange(of: store.lastRefresh) { reload() }
        .onChange(of: pending) { reload() }
        .onChange(of: store.draftRevisions[id]) { reload() }
        .sheet(isPresented: $asking) { IOSAskBackSheet(draft: draft, request: request) }
        .sheet(isPresented: $snoozing) {
            IOSSnoozeSheet(presented: $snoozing) { until in
                perform { try await $0.snooze(id, until: until) }
            }
        }
    }

    private func reload() {
        draft.load()
        session?.reload()
    }

    func send(
        _ answer: AnswerPayload, for target: DecisionRequest, correcting base: EventId?
    ) async throws {
        let (earlier, earlierUnfiltered) = (store.projection, store.unfilteredProjection)
        try await store.perform {
            try await $0.submit(answer, for: target, correcting: base)
        } committed: {
            advance(store.projection.destination(
                afterAnswering: target.identity.requestId,
                correcting: base != nil,
                from: earlier,
                unfiltered: store.unfilteredProjection, earlierUnfiltered: earlierUnfiltered
            ))
        }
    }
}

extension IOSRequestReaderView {
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            IdentityHeader(request: request)
            if let expiry = request.revision.expiresAt, kind != .permission {
                let verb = expired ? "Expired" : "Expires"
                Label("\(verb) \(expiry.date.inboxTimestamp)", systemImage: "clock")
                    .monospacedDigit()
            }
            let clarifications = embeds ? request.clarificationsOutsideVersions :
                request.clarifications
            ForEach(clarifications.indices, id: \.self) { index in
                let clarification = clarifications[index]
                QuestionLines(question: clarification.question).font(.headline)
                if let reply = clarification.reply {
                    ReplyLines(lines: request.replyLines(reply))
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        if store.cache.muted.contains(request.identity.projectId) {
            Label("Project muted", systemImage: "bell.slash")
        }
        if let date = store.cache.snoozed[id], date > Date() {
            Label("Snoozed until \(date.inboxTimestamp)", systemImage: "clock")
        }
        if store.failure != nil {
            SyncBanner(store: store) { Task { try? await store.refresh() } }
        }
        if let conflict = store.cache.conflicts[id] {
            Label("Not sent · \(NotSentNotice.reason(conflict)). Draft kept.",
                  systemImage: "exclamationmark.triangle")
        }
        if let replaced {
            ReplacedAnswerNotice(lines: replaced, reload: { retarget(true) },
                                 replace: { retarget(false) })
        }
        if correcting, !editable {
            Button("Back to receipt") { correcting = false }.frame(minHeight: 44)
        }
        if let issue = draft.issue {
            Text(issue).foregroundStyle(.red)
        }
        if sending {
            ProgressView("Sending")
        } else if pending, correcting {
            let status = RequestDetailPresentation(request, cache: store.cache).status
            Label(status.rawValue, systemImage: "clock")
        }
    }

    @ViewBuilder private func details(
        _ layout: DecisionCardPresentation.EvidenceLayout
    ) -> some View {
        SupplementaryEvidenceSection(items: request.blinded ? [] : layout.supplementary) { item in
            attachment(item)
        }
        if embeds {
            embedded
        } else {
            IOSDecisionControlsView(draft: draft, files: files, editable: editable)
        }

        if case let .choice(spec) = request.interaction {
            UnifiedNoteField(text: draft.replyText, spec: spec).disabled(!editable)
                .decisionBoundary(spec.noteRequired == true || embeds)
            ChoiceEvidenceSection(layout: layout, evidence: attachment)
            if files != nil {
                draft.shelf(files: files).disabled(!editable)
            }
        } else if editable, !correcting, kind != .permission, kind != .response {
            DisclosureGroup("Private note") {
                TextField("Private note", text: draft.text(\.generalNote), axis: .vertical)
                    .lineLimit(3...).draftField()
            }
            .frame(minHeight: 44)
        }
        if store.cache.conflicts[id] != nil, !editable {
            recovery(draft.document, labels: request)
        }
        ForEach(draft.recovered) { recovery($0.draft, labels: $0.request ?? request) }
    }

    private func attachment(_ item: Attachment) -> some View {
        IOSAttachmentView(request: request, attachment: item, files: files,
                          label: item.visibleLabel(blind: request.blinded))
    }

    private func recovery(_ saved: DraftDocument, labels: DecisionRequest) -> some View {
        DisclosureGroup("Saved draft · Revision \(saved.baseRevision)") {
            VStack(alignment: .leading) {
                let lines = labels.recoveryLines(saved)
                ForEach(lines.indices, id: \.self) { Text(lines[$0]) }
                if editable, saved.baseRevision == request.revision.revision {
                    Button("Use this draft") {
                        draft.restore(saved)
                        session?.reload()
                    }
                }
            }
            .textSelection(.enabled)
        }
    }
}

extension IOSRequestReaderView {
    private var menu: some View {
        let project = request.identity.projectId
        let muted = store.cache.muted.contains(project)
        return Menu {
            RequestLinks(request: request)
            if editable, !correcting {
                Button("Ask back", systemImage: "bubble.left") { asking = true }
            }
            if supported {
                if (store.cache.snoozed[id] ?? .distantPast) > Date() {
                    Button("End snooze") { perform { try await $0.snooze(id, until: nil) } }
                } else {
                    Button("Snooze", systemImage: "clock") { snoozing = true }
                }
                Button(muted ? "Unmute project" : "Mute project", systemImage: "bell.slash") {
                    perform { try await $0.mute(project, muted: !muted) }
                }
            }
        } label: {
            Label("Request actions", systemImage: "ellipsis.circle")
        }.tint(.primary)
    }

    func perform(_ action: @escaping (InboxActionController) async throws -> Void) {
        Task {
            do {
                try await store.perform(action)
            } catch {
                draft.report(error)
            }
        }
    }
}

private final class ReaderLifetime {
    let draft: ReaderDraft

    init(_ draft: ReaderDraft) {
        self.draft = draft
    }

    deinit {
        Task { @MainActor [draft] in draft.close() }
    }
}

private extension UITextView {
    @objc func revealCaret() {
        // UIKit posts text and keyboard changes before SwiftUI updates the layout.
        DispatchQueue.main.async { [self] in
            let ancestors = sequence(first: self as UIView, next: \.superview).dropFirst()
            guard let caret = selectedTextRange?.end,
                  let card = ancestors.lazy.compactMap({ $0 as? UIScrollView }).first
            else { return }
            let line = caretRect(for: caret).insetBy(dx: 0, dy: -12)
            card.scrollRectToVisible(convert(line, to: card), animated: false)
        }
    }
}
