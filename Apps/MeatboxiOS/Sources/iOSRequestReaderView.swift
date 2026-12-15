import MeatboxCore
import SwiftUI

struct IOSRequestReaderView: View {
    private let notifications = NotificationCenter.default
    let store: InboxStore
    let request: DecisionRequest
    let files: AttachmentStore?
    let transport: HTTPInboxTransport?
    @State var draft: ReaderDraft
    @State var session: DraftSession?
    @Binding var correcting: Bool
    let base: EventId?
    let retarget: (Bool) -> Void
    @State var correction: DraftSession?
    @State var asking = false
    @State private var keyboard = false
    @State private var sending = false
    @State private var snoozing = false
    @State private var expired = false
    @State private var refreshes = 0
    @Environment(\.dynamicTypeSize) private var size

    init(
        store: InboxStore, request: DecisionRequest, files: AttachmentStore?,
        transport: HTTPInboxTransport?, correcting: Binding<Bool>, base: EventId?,
        retarget: @escaping (Bool) -> Void
    ) {
        _correcting = correcting
        self.base = base
        self.retarget = retarget
        let editing = correcting.wrappedValue
        _correction = State(initialValue: editing ? try? DraftSession(correcting: request) : nil)
        self.store = store
        self.request = request
        self.files = files
        self.transport = transport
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

    private var kind: InteractionKind {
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

    private var inline: Bool {
        size.isAccessibilitySize || keyboard
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                header
                status
                if supported {
                    details
                } else {
                    Label("Update Meatbox to review this request.", systemImage: "arrow.up.circle")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            if inline, editable {
                footer
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !inline, editable {
                footer
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { menu }
        .refreshable {
            try? await store.refresh()
            reload()
            refreshes += 1
        }
        .environment(\.attachmentRefreshes, refreshes)
        .onAppear { draft.load() }
        .onDisappear { draft.close() }
        .onReceive(notifications.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboard = true
        }
        .onReceive(notifications.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboard = false
        }
        .task(id: request.revision.expiresAt) {
            guard let expiry = request.revision.expiresAt else { return }
            let remaining = expiry.instant.timeIntervalSinceNow
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            if !Task.isCancelled {
                expired = true
            }
        }
        .onChange(of: store.cache.cursor) { reload() }
        .onChange(of: pending) { reload() }
        .onChange(of: store.unsynced.contains(id)) { _, unsynced in
            if !unsynced {
                reload()
            }
        }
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

    private var footer: some View {
        IOSDecisionFooterView(draft: draft, request: request, embeds: embeds, base: base,
                              correcting: $correcting, asking: $asking, sending: $sending)
    }
}

extension IOSRequestReaderView {
    private var header: some View {
        let copy = request.presentation
        let mark = ProjectMark(id: request.identity.projectId, name: copy.projectDisplay)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                ProjectBadge(mark: mark)
                VStack(alignment: .leading) {
                    Text(mark.name).font(.headline)
                    Text(request.revision.receivedAt.instant.formatted(
                        date: .long,
                        time: .standard
                    ))
                    .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Text(copy.question).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            ConversationLink(request: request)
            if let disclosure = PermissionReviewModel.directionDisclosure(for: request) {
                Label(disclosure, systemImage: "info.circle")
            }
            if let lead = copy.lead ?? copy.summary, lead != copy.question {
                Text(lead)
            }
            if let context = copy.context {
                Text(context).foregroundStyle(.secondary)
            }
            if let waits = copy.whatWaits, waits != copy.question {
                Label(waits, systemImage: "hourglass")
                    .font(.subheadline)
            }
            if let change = request.revision.changeSummary {
                Label(change, systemImage: "arrow.triangle.2.circlepath")
            }
            ForEach(request.clarifications.indices, id: \.self) { index in
                let clarification = request.clarifications[index]
                Text(clarification.question.text).font(.headline)
                if let reply = clarification.reply {
                    Text(reply.text)
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        if store.cache.muted.contains(request.identity.projectId) {
            Label("Project muted", systemImage: "bell.slash")
        }
        if let date = store.cache.snoozed[id], date > Date() {
            Label("Snoozed until \(date.formatted())", systemImage: "clock")
        }
        if store.freshness != .live {
            Label("Offline", systemImage: "wifi.slash")
        }
        if let conflict = store.cache.conflicts[id] {
            Label("Not sent · \(conflict.replacingOccurrences(of: "_", with: " ")). Draft kept.",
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
            Label(InboxStatus.correction.rawValue, systemImage: "clock")
        }
        if store.unsynced.contains(id) {
            Label("Draft on iPhone", systemImage: "circle.fill")
        }
    }

    @ViewBuilder private var details: some View {
        if !request.blinded {
            let inline = request.inlineAttachments
            let comparing = embeds && kind == .choice
            let shown = request.evidence.attachments.filter {
                !inline.contains($0.id) || comparing && !$0.mediaType.hasPrefix("image/")
            }
            ForEach(shown, id: \.id) { item in
                if item.webBrief != nil, let files {
                    IOSBriefEvidence(request: request, item: item, files: files) {
                        asking = true
                    }
                    .containerRelativeFrame(.vertical)
                } else {
                    Text(item.accessibleDescription)
                    IOSAttachmentView(attachment: item, files: files,
                                      label: item.accessibleDescription)
                }
            }
        }
        if embeds {
            embedded
        } else {
            IOSDecisionControlsView(draft: draft, files: files, editable: editable)
        }
        if editable, !correcting, kind != .permission {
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
            Button("Copy request link", systemImage: "link") {
                UIPasteboard.general.url = try? InboxActionController.copyLink(for: request)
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
        }
    }

    private func perform(_ action: @escaping (InboxActionController) async throws -> Void) {
        Task {
            do {
                try await store.perform(action)
            } catch {
                draft.report(error)
            }
        }
    }
}
