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
    private var request: DecisionRequest {
        editor.request
    }

    private var review: MacReview {
        editor.review
    }

    private var workspace: MacWorkspace {
        editor.surface.workspace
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
                            MacEvidenceView(item: item, workspace: workspace,
                                            blind: request.blinded)
                        }
                        choiceEvidence
                        let kind = InteractionKind(request.interaction)
                        interaction.disabled(
                            !editor.writable && ![.rank, .rate, .buildCheck].contains(kind)
                        )
                        clarifications
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            if let problem = review.problem {
                Label(problem, systemImage: "exclamationmark.triangle").padding(10)
            }
            Divider()
            MacActionBar(editor: editor)
        }
        .onChange(of: editor.writable, initial: true) {
            let presenter = DecisionActionPresenter(request)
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
        case let .permission(spec): MacPermissionTerms(spec: spec)
        case let .subset(spec): MacSubsetView(editor: editor, spec: spec)
        case let .rank(spec): MacRankingView(editor: editor, spec: spec)
        case let .rate(spec): MacRatingView(editor: editor, spec: spec)
        case let .buildCheck(spec): MacBuildView(editor: editor, spec: spec)
        case .unknown: EmptyView()
        }
    }

    @ViewBuilder private var choiceEvidence: some View {
        if case let .choice(spec) = request.interaction {
            let pairs = spec.comparisonManifest?.pairs ?? []
            ForEach(spec.choices.indices, id: \.self) { index in
                let choice = spec.choices[index]
                if !choice.attachmentIds.isEmpty {
                    Text(choice.label).font(.headline)
                    ForEach(choice.attachmentIds.indices, id: \.self) { row in
                        let id = choice.attachmentIds[row]
                        if let paired = pairs.firstIndex(where: {
                            $0.beforeAttachmentId == id || $0.afterAttachmentId == id
                        }) {
                            let side = pairs[paired].beforeAttachmentId == id ? "Before" : "After"
                            Text("\(pairTitle(pairs[paired], at: paired)) · \(side)")
                        } else {
                            evidence(id)
                        }
                    }
                }
            }
            comparisonPairs(pairs)
        }
    }

    private func comparisonPairs(_ pairs: [ComparisonPair]) -> some View {
        ForEach(pairs.indices, id: \.self) { index in
            let pair = pairs[index]
            Text(pairTitle(pair, at: index)).font(.headline)
            if pair.isException, let summary = pair.exceptionSummary {
                Text(summary)
            }
            Text("Before").font(.caption).foregroundStyle(.secondary)
            evidence(pair.beforeAttachmentId)
            Text("After").font(.caption).foregroundStyle(.secondary)
            evidence(pair.afterAttachmentId)
        }
    }

    @ViewBuilder private func evidence(_ id: AttachmentId?) -> some View {
        if let item = request.viewable(id) {
            MacEvidenceView(item: item, workspace: workspace, blind: request.blinded)
        } else {
            Label("Missing evidence", systemImage: "exclamationmark.triangle")
        }
    }

    private func pairTitle(_ pair: ComparisonPair, at index: Int) -> String {
        pair.name.isEmpty ? "Pair \(index + 1)" : "Pair \(index + 1) · \(pair.name)"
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
        let labels = SpecLabels(editor.request)
        if prior != nil || !inputs.isEmpty {
            DisclosureGroup("Draft from revision \(editor.request.revision.revision - 1)") {
                if let prior {
                    DraftSummary(draft: prior, labels: editor.review.previousLabels)
                }
                ForEach(inputs.indices, id: \.self) { Text(inputs[$0]).textSelection(.enabled) }
            }
        }
        ForEach(editor.review.conflicts, id: \.branchId) { branch in
            DisclosureGroup("Conflicting draft · \(branch.draft.updatedAt.local)") {
                DraftSummary(draft: branch.draft, labels: labels)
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
    let labels: SpecLabels

    var body: some View {
        if let text = draft.generalNote {
            Text(text).textSelection(.enabled)
        }
        if let choice = draft.selectedChoiceId.flatMap(labels.choice) {
            Text(choice).textSelection(.enabled)
        }
        if let question = draft.askBackDraft {
            Text(question).textSelection(.enabled)
        }
        ForEach(draft.scopeExtensions, id: \.self) { scope in
            Label(scope, systemImage: "plus.circle").textSelection(.enabled)
        }
        ForEach(draft.items.indices, id: \.self) { index in
            let item = draft.items[index]
            VStack(alignment: .leading, spacing: 4) {
                Text(labels.item(item, position: index)).fontWeight(.medium)
                ForEach(details(item), id: \.self) { Text($0).textSelection(.enabled) }
            }
        }
    }

    private func details(_ item: ItemDraft) -> [String] {
        let playhead = item.playheadMs.map {
            Duration.milliseconds(Int64(clamping: $0.value))
                .formatted(.time(pattern: .minuteSecond))
        }
        let count = item.pins.count
        let pins = count == 0 ? nil : "\(count) \(count == 1 ? "pin" : "pins")"
        return [item.note, item.ratingDraft.map(labels.score), playhead, pins].compactMap(\.self)
    }
}
