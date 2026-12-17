import MeatboxCore
import SwiftUI

struct MacReaderDestination: View {
    let surface: MacSurface
    @State private var failure: String?

    private var request: DecisionRequest? {
        guard let id = surface.selection else { return nil }
        return surface.workspace.store?.cache.requests[id]
    }

    @State private var now = Date()

    var body: some View {
        Group {
            if let request, let store = surface.workspace.store, request.revision.state != .staged {
                let draft = request.revision.state == .open &&
                    store.unsynced.contains(request.identity.requestId)
                VStack(spacing: 0) {
                    ProjectLine(request: request, draft: draft,
                                conversation: surface.conversation(request))
                    ReaderDivider()
                    MacBanners(surface: surface)
                    content(request, store: store)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                VStack(spacing: 0) {
                    MacBanners(surface: surface)
                    ContentUnavailableView("Request unavailable", systemImage: "tray")
                }
            }
        }
        .task(id: request?.revision.expiresAt) {
            now = Date()
            guard let date = request?.revision.expiresAt?.date, date > now else { return }
            try? await Task.sleep(for: .seconds(date.timeIntervalSinceNow))
            if !Task.isCancelled {
                now = Date()
            }
        }
    }

    @ViewBuilder private func content(_ request: DecisionRequest, store: InboxStore) -> some View {
        let detail = RequestDetailPresentation(request, cache: store.cache, now: now)
        let active = surface.workspace.reviews[request.identity.requestId]
            .flatMap { $0.matches(request, in: store) ? $0 : nil }
        let id = request.identity.requestId
        if surface.changed == id, detail.status.editable {
            RevisionNotice(request: request) { surface.changed = nil }
        } else if !detail.status.editable, active?.correcting != true {
            MacReceiptView(surface: surface, store: store, request: request) {
                begin(request, store: store, correcting: true)
            }
            .id(detail.record?.eventId)
            .id(request.revision.state)
            .id(request.revision.revision)
            .onAppear {
                active?.cancelCorrection()
                store.release(id, surface: surface.id)
            }
            if let failure {
                Text(failure)
            }
        } else if let active {
            MacRequestReaderView(editor: MacEditor(review: active, surface: surface))
                .id(ObjectIdentifier(active))
                .onAppear { store.editHere(id, surface: surface.id) }
        } else if let failure {
            ContentUnavailableView(failure, systemImage: "exclamationmark.triangle")
            Button("Retry") { self.failure = nil }
        } else {
            ProgressView().onAppear { begin(request, store: store, correcting: false) }
        }
    }

    private func begin(_ request: DecisionRequest, store: InboxStore, correcting: Bool) {
        failure = nil
        do {
            let editor = try surface.workspace.review(request, in: store)
            if correcting {
                try editor.correct()
            }
            store.editHere(request.identity.requestId, surface: surface.id)
            try editor.reload()
        } catch { failure = error.localizedDescription }
    }
}

private extension ScrollViewProxy {
    func revealNotices<Value>(_: Value?, _ value: Value?) {
        if value != nil {
            scrollTo("notices", anchor: .top)
        }
    }
}

struct MacRequestReaderView: View {
    let editor: MacEditor
    @Environment(\.colorScheme) private var scheme
    private var request: DecisionRequest {
        editor.request
    }

    private var review: MacReview {
        editor.review
    }

    private var workspace: MacWorkspace {
        editor.surface.workspace
    }

    private var inFlow: Bool {
        editor.surface.constrained && !editor.surface.detached
    }

    private var conflict: String? {
        editor.store.cache.conflicts[editor.id]
    }

    var body: some View {
        ScrollViewReader { proxy in
            reader
                .onChange(of: review.problem, initial: true, proxy.revealNotices)
                .onChange(of: conflict, initial: true, proxy.revealNotices)
                .onChange(of: review.replaced, initial: true, proxy.revealNotices)
        }
    }

    private var reader: some View {
        let bar = MacActionBar(editor: editor)
        let hasNotice = review.problem != nil || conflict != nil || review.replaced != nil
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                Group(subviews: notices) { items in
                    if !items.isEmpty {
                        VStack(alignment: .leading, spacing: 8) { items }.id("notices")
                    }
                }
                if !ContractCompatibility.checkWriteSupport(request).isEmpty {
                    Label("Upgrade Meatbox to review this request.", systemImage: "lock")
                    if case let .unknown(action) = request.interaction {
                        if let summary = action.summary {
                            Text(summary)
                        }
                    }
                } else {
                    if editor.supported, !editor.ownsLease {
                        HStack {
                            Label("Read only", systemImage: "lock")
                            Button("Edit Here") {
                                editor.store.editHere(editor.id, surface: editor.surface.id)
                            }
                        }
                    }
                    if !review.correcting {
                        MacDraftRecovery(editor: editor)
                    }
                    ForEach(request.supplementary, id: \.contentKey) { item in
                        if item.webBrief != nil, let media = workspace.media {
                            MacBriefEvidence(request: request, item: item, media: media)
                                .containerRelativeFrame(.vertical)
                        } else {
                            MacEvidenceView(item: item, workspace: workspace,
                                            blind: request.blinded)
                        }
                    }
                    if editor.embedsSubmission {
                        embedded
                    } else {
                        choiceEvidence(images: true)
                        interaction.disabled(!editor.writable)
                    }
                    clarifications
                }
                if inFlow, bar.hasContent {
                    ReaderDivider()
                    bar
                }
            }
            .frame(maxWidth: request.wide ? .infinity : 780, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Appearance.inset)
            .padding(.vertical, 16)
            .readerTypography(scheme)
        }
        .modifier(ReaderScroll(viewport: editor.visual && !hasNotice ? editor.viewport : nil))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !inFlow, bar.hasContent {
                VStack(spacing: 0) {
                    ReaderDivider()
                    bar
                }
                .background(editor.surface
                    .detached ? Color(nsColor: .windowBackgroundColor) : .black)
            }
        }
        .onChange(of: editor.writable, initial: true) {
            let presenter = DecisionActionPresenter(request)
            guard editor.surface.selection == editor.id else { return }
            if editor.writable, presenter.allowsGenericKeyboardSubmit {
                editor.surface.submit = { editor.send() }
            } else {
                editor.surface.submit = nil
            }
        }
        .onDisappear {
            if editor.surface.selection == editor.id {
                editor.surface.submit = nil
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if let problem = review.problem {
            Label(problem, systemImage: "exclamationmark.triangle").padding(10)
        }
        if review.correcting, editor.pending {
            Label(InboxStatus.correction.rawValue, systemImage: "clock").padding(10)
        }
        if let conflict {
            NotSentNotice(code: conflict).padding(10)
        }
        if let lines = review.replaced {
            ReplacedAnswerNotice(lines: lines, reload: {
                do { try review.correct() } catch { review.problem = error.localizedDescription }
            }, replace: review.replaceLatest).padding(10)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            IdentityHeader(request: request)
            let permission = InteractionKind(request.interaction) == .permission
            if let expiry = request.revision.expiresAt, !permission {
                let verb = expiry.instant <= .now ? "Expired" : "Expires"
                Label("\(verb) \(expiry.local)", systemImage: "clock").monospacedDigit()
            }
        }
    }
}

extension MacRequestReaderView {
    @ViewBuilder private var interaction: some View {
        switch request.interaction {
        case let .choice(spec): MacChoiceView(editor: editor, spec: spec)
        case let .response(spec): MacResponseView(editor: editor, spec: spec)
        default: EmptyView()
        }
    }

    @ViewBuilder private var embedded: some View {
        let correcting = editor.review.correcting
        let offer = { (answer: AnswerPayload?) in editor.review.primary = answer }
        switch request.interaction {
        case let .choice(spec):
            if let media = workspace.media {
                ComparisonReview(request: request, attachments: media, writable: editor.writable,
                                 draft: editor.review.document.visualDraft,
                                 save: { draft in editor.edit { $0.setVisualDraft(draft) } },
                                 viewport: editor.viewport,
                                 replyText: editor.review.document.replyText,
                                 replyAttachments: editor.review.document.replyAttachments,
                                 offer: offer, order: { editor.review.choiceOrder = $0 })
            }
            choiceEvidence(images: false)
            UnifiedNoteField(text: editor.replyText, spec: spec)
                .disabled(!editor.writable)
            editor.shelf
                .disabled(!editor.writable)
        case .permission: permission
        case let .subset(spec):
            SubsetSelectionMacView(
                request: request,
                spec: spec,
                selected: editor.subset,
                writable: editor.writable,
                recheck: { editor.submit(.subset($0), correcting: correcting) },
                offer: offer
            )
        default:
            if let session = editor.review.studySession {
                study(session, media: workspace.media, correcting: correcting, offer: offer)
            } else {
                Label("Evidence unavailable", systemImage: "exclamationmark.triangle")
            }
        }
    }

    @ViewBuilder private func study(
        _ session: DraftSession, media: AttachmentStore?, correcting: Bool,
        offer: @escaping (AnswerPayload?) -> Void
    ) -> some View {
        let submit = { (answer: AnswerPayload) in editor.submit(answer, correcting: correcting) }
        switch request.interaction {
        case .rank:
            BlindStudyView(request: request, store: media, session: session,
                           writable: editor.writable, correcting: correcting, submit: submit,
                           offer: offer)
        case .rate:
            MediaReviewView(request: request, store: media, session: session,
                            writable: editor.writable, correcting: correcting, submit: submit,
                            offer: offer)
        default:
            DeviceCheckMacView(request: request, session: session, store: media,
                               writable: editor.writable, correcting: correcting, submit: submit)
        }
    }

    @ViewBuilder private var permission: some View {
        if let review = try? PermissionReviewModel(request) {
            let store = editor.store
            PermissionReviewMacView(
                context: PermissionContext(review: review,
                                           account: store.engine.drafts.account.accountId,
                                           online: store.freshness == .live && editor.ownsLease,
                                           revoked: false),
                actions: InboxActionController(engine: store.engine),
                refresh: { try await store.refresh() },
                reload: { try await store.reload() }
            )
        } else if request.revision.state == .open {
            Label("Permission terms could not be verified", systemImage: "exclamationmark.triangle")
        }
    }

    @ViewBuilder private func choiceEvidence(images: Bool) -> some View {
        if case let .choice(spec) = request.interaction {
            let choices = spec.orderedChoices
            ForEach(choices.indices, id: \.self) { index in
                let choice = choices[index]
                let ids = choice.attachmentIds.filter { id in
                    images || request.viewable(id)?.mediaType.hasPrefix("image/") != true
                }
                if !ids.isEmpty {
                    Text(choice.label).font(.headline)
                    ForEach(ids.indices, id: \.self) { row in
                        if let item = request.viewable(ids[row]) {
                            MacEvidenceView(item: item, workspace: workspace,
                                            blind: request.blinded)
                        } else {
                            Label("Missing evidence", systemImage: "exclamationmark.triangle")
                        }
                    }
                }
            }
        }
    }

    private var clarifications: some View {
        ForEach(request.clarifications.indices, id: \.self) { index in
            let exchange = request.clarifications[index]
            Divider()
            Text(exchange.question.text).fontWeight(.medium)
            if let reply = exchange.reply {
                Text(reply.text)
            } else {
                Label("Waiting for reply", systemImage: "clock")
            }
        }
    }
}

private struct MacDraftRecovery: View {
    let editor: MacEditor

    var body: some View {
        let prior = editor.review.previous
        let inputs = editor.review.previousInputs
        if prior != nil || !inputs.isEmpty {
            DisclosureGroup("Draft from revision \(editor.request.revision.revision - 1)") {
                if let prior {
                    DraftSummary(draft: prior, request: editor.request)
                }
                ForEach(inputs.indices, id: \.self) { Text(inputs[$0]).textSelection(.enabled) }
            }
        }
        ForEach(editor.review.conflicts, id: \.branchId) { branch in
            DisclosureGroup("Conflicting draft · \(branch.draft.updatedAt.local)") {
                DraftSummary(draft: branch.draft, request: editor.request)
                Button("Use This Draft") { editor.adopt(branch) }
                    .disabled(!editor.writable)
            }
        }
    }
}

private struct DraftSummary: View {
    let draft: DraftDocument
    let request: DecisionRequest

    var body: some View {
        let lines = request.recoveryLines(draft)
        ForEach(lines.indices, id: \.self) { Text(lines[$0]).textSelection(.enabled) }
    }
}
