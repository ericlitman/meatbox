import MeatboxCore
import SwiftUI

struct MacReaderDestination: View {
    let surface: MacSurface
    @State private var review: MacReview?
    @State private var failure: String?

    private var request: DecisionRequest? {
        guard let id = surface.selection else { return nil }
        return surface.workspace.store?.cache.requests[id]
    }

    var body: some View {
        Group {
            if let review, let request, review.matches(request, in: surface.workspace.store) {
                MacRequestReaderView(editor: MacEditor(review: review, surface: surface))
                    .id(ObjectIdentifier(review))
            } else if let failure {
                ContentUnavailableView(failure, systemImage: "exclamationmark.triangle")
            } else {
                ContentUnavailableView("Request unavailable", systemImage: "tray")
            }
        }
        .onChange(of: request, initial: true) { _, next in
            failure = nil
            guard let next, let store = surface.workspace.store else {
                review = nil
                return
            }
            do {
                review = try surface.workspace.review(next, in: store)
            } catch { failure = error.localizedDescription }
        }
    }
}

struct MacRequestReaderView: View {
    let editor: MacEditor
    @State private var asking = false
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

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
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
                        MacReceiptView(editor: editor)
                        ForEach(request.supplementary, id: \.id) { item in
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
                    if inFlow {
                        actions
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            if !inFlow {
                actions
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

    @ViewBuilder private var actions: some View {
        if let problem = review.problem {
            Label(problem, systemImage: "exclamationmark.triangle").padding(10)
        }
        Divider()
        MacActionBar(editor: editor, asking: $asking)
    }

    private var header: some View {
        let copy = request.presentation
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text(copy.projectDisplay).fontWeight(.semibold)
                Spacer()
                Text(request.revision.receivedAt.local).monospacedDigit()
                    .foregroundStyle(.secondary)
            }.font(.callout)
            Text(copy.question).font(.title2.bold()).textSelection(.enabled)
            if let url = InboxActionController.openSource(for: request) {
                Button("Talk it through", systemImage: "bubble.left.and.text.bubble.right") {
                    if !NSWorkspace.shared.open(url) {
                        review.problem = "Couldn’t open the source conversation."
                    }
                }
            }
            if let change = request.revision.changeSummary {
                Label(change, systemImage: "arrow.triangle.2.circlepath")
            }
            if let lead = copy.lead, lead != copy.question {
                Text(lead)
            }
            if let summary = copy.summary, summary != copy.question, summary != copy.lead {
                Text(summary)
            }
            if let context = copy.context {
                Text(context).foregroundStyle(.secondary)
            }
            if let waits = copy.whatWaits {
                LabeledContent("Waiting on", value: waits)
            }
            if let expiry = request.revision.expiresAt {
                let verb = expiry.instant <= .now ? "Expired" : "Expires"
                Label("\(verb) \(expiry.local)", systemImage: "clock").monospacedDigit()
            }
            if let disclosure = PermissionReviewModel.directionDisclosure(for: request) {
                Label(disclosure, systemImage: "info.circle")
            }
        }
    }

    @ViewBuilder private var interaction: some View {
        switch request.interaction {
        case let .choice(spec): MacChoiceView(editor: editor, spec: spec)
        case let .response(spec): MacResponseView(editor: editor, spec: spec)
        case let .artifact(spec):
            Label("For reference", systemImage: "info.circle").font(.headline)
            Text(spec.whatChanged)
            if let summary = spec.sourceSummary {
                Text(summary)
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private var embedded: some View {
        let correcting = editor.review.correcting
        let offer = { (answer: AnswerPayload?) in editor.review.primary = answer }
        switch request.interaction {
        case .choice:
            if let media = workspace.media {
                ComparisonReview(request: request, attachments: media, writable: editor.writable,
                                 draft: editor.review.document.visualDraft,
                                 save: { draft in editor.edit { $0.setVisualDraft(draft) } },
                                 onSend: { editor.submit(.choice($0), correcting: correcting) },
                                 onAskBack: { asking = true }, offer: offer)
            }
            choiceEvidence(images: false)
            TextField("Private note", text: editor.field(\.generalNote).text, axis: .vertical)
                .disabled(!editor.writable)
        case .permission: permission.containerRelativeFrame(.vertical)
        case let .subset(spec):
            SubsetSelectionMacView(spec: spec, selected: editor.subset, writable: editor.writable,
                                   recheck: { editor.submit(.subset($0), correcting: correcting) },
                                   offer: offer)
                .containerRelativeFrame(.vertical)
        default:
            if let session = editor.review.studySession {
                study(session, media: workspace.media, correcting: correcting, offer: offer)
                    .containerRelativeFrame(.vertical)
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
            ForEach(spec.choices.indices, id: \.self) { index in
                let choice = spec.choices[index]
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

private struct MacReceiptView: View {
    let editor: MacEditor

    var body: some View {
        if let conflict = editor.store.cache.conflicts[editor.id] {
            Label("Submission not accepted · \(conflict)", systemImage: "exclamationmark.triangle")
        }
        if editor.pending {
            if case .permission = editor.request.interaction {
                Text("Confirmation unverified. Refresh to check receipt.")
            } else {
                Label("Queued for sync", systemImage: "clock.arrow.circlepath")
            }
        }
        if case let .answered(record) = editor.request.outcome {
            let delivery = editor.store.cache.deliveries[record.eventId]
            let title = switch delivery {
            case .acknowledged: "Agent acknowledged"
            case .saved, .transportAccepted: "Answer saved, waiting for agent"
            case .retired: "Retired"
            case nil: "Answered"
            }
            Label("\(title) · \(record.answeredAt.local)", systemImage: "checkmark.circle")
            Text(receipt(record.submission.answer)).textSelection(.enabled)
        } else if editor.request.revision.state.isTerminal {
            Text(editor.request.revision.state.rawValue.capitalized).font(.headline)
        }
        if editor.store.unsynced.contains(editor.id) {
            Label("Draft on this Mac", systemImage: "icloud.slash").font(.caption)
        }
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

    private func receipt(_ answer: AnswerPayload) -> String {
        switch answer {
        case let .choice(value):
            let label = DecisionActionPresenter(editor.request, choice: value.selectedChoiceId)
            return ([value.customResponse ?? label.primary] + value.scopes).joined(separator: " · ")
        case let .response(value): return value.text
        case let .permission(value):
            return permissionReceipt(value.decision)
        case let .subset(value): return value.selectedItemIds.joined(separator: ", ")
        case let .buildCheck(value): return "\(value.observedBuild) · \(value.disposition.rawValue)"
        case let .rank(value):
            return studyReceipt(value.result)
        case let .rate(value):
            return studyReceipt(value.result)
        case .unknown:
            return "Answered"
        }
    }

    private func studyReceipt(_ result: RankingResult) -> String {
        if case .earlyStop = result {
            return "Stopped early"
        }
        return "Ranking sent"
    }

    private func studyReceipt(_ result: RatingResult) -> String {
        if case .earlyStop = result {
            return "Stopped early"
        }
        return "Ratings sent"
    }

    private func permissionReceipt(_ decision: GrantDecision) -> String {
        if case let .approve(approval) = decision {
            return "Authorized once · \(approval.totalCap.display)"
        }
        return "Declined"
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
