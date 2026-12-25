import MeatboxCore
import SwiftUI

struct ReceiptContent<EvidenceView: View>: View {
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady
    let request: DecisionRequest
    let store: InboxStore
    let transport: HTTPInboxTransport?
    let files: AttachmentStore?
    let change: () -> Void
    let replace: (RequestId) -> Void
    @ViewBuilder let evidence: (DecisionRequest, Attachment) -> EvidenceView
    @Environment(\.colorScheme) private var scheme
    @State private var revision: DecisionRequest?
    @State private var replacement: RequestId?
    @State private var lookupFailed = false
    @State private var saved: [RecoveredDraft] = []
    @State private var attempt = 0
    @State private var wide = false
    @State private var players = EvidencePlayers()
    @Environment(\.palette) private var palette

    private struct LoadKey: Equatable {
        let attempt: Int
        let cursor: UInt64?
        let conflict: String?
        let request: DecisionRequest
    }

    private var detail: RequestDetailPresentation {
        RequestDetailPresentation(request, cache: store.cache, revision: revision)
    }

    var body: some View {
        let detail = detail
        let card = detail.original.map { DecisionCardPresentation($0, comparing: files != nil) }
        ScrollView {
            let columns = wide && detail.original?.reviewsVisually == true
            let layout = columns ? AnyLayout(HStackLayout(alignment: .top, spacing: 24)) :
                AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            layout {
                VStack(alignment: .leading, spacing: 16) {
                    if let original = detail.original {
                        IdentityHeader(request: original, receipt: true)
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Original options unavailable")
                            Button("Retry") { attempt += 1 }
                        }
                    }
                    answerCard(detail, files: columns ? nil : files).decisionBoundary()
                    ReceiptTerms(request: request, detail: detail)
                    ForEach(saved) { item in
                        DisclosureGroup("Saved draft · Revision \(item.draft.baseRevision)") {
                            let lines = (item.request ?? request).recoveryLines(item.draft)
                            ForEach(lines.indices, id: \.self) { Text(verbatim: lines[$0]) }
                        }
                        .fullRowDisclosure()
                    }
                    if store.failure != nil {
                        SyncBanner(store: store, refresh: refresh)
                    }
                    if heavyAttachmentsReady {
                        screenshots(detail)
                    }
                    history(detail)
                    if !detail.options.isEmpty {
                        OptionsGroup(options: detail.options, local: detail.record == nil)
                    }
                    ProjectMuteButton(store: store, project: request.identity.projectId)
                        .foregroundStyle(Color.meatbox)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if heavyAttachmentsReady, let card, card.hasEvidence {
                    VStack(alignment: .leading, spacing: 8) {
                        attachments(card)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.evidencePlayers, players)
                }
            }
            #if os(macOS)
            .frame(
                maxWidth: card?.attachedSize(ear: 0).body == .wide ? .infinity : 780,
                alignment: .leading
            )
            .frame(maxWidth: .infinity)
            #else
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Appearance.inset)
            #endif
            .padding(.top, 16).padding(.bottom, 24)
            .font(Appearance.body)
            .readerTypography(scheme)
            .textSelection(.enabled)
            .readerContent()
        }
        #if os(macOS)
        .modifier(ReaderMargins())
        #endif
        .modifier(ReaderScroll(viewport: nil))
        .onGeometryChange(for: Bool.self) { $0.size.width >= 900 } action: { wide = $0 }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer(detail) }
        .onChange(of: detail.status) {
            AccessibilityNotification.Announcement(detail.status.rawValue).post()
        }
        .task(id: LoadKey(attempt: attempt, cursor: store.cache.cursor,
                          conflict: detail.conflict, request: request)) { await load(detail) }
    }

    private func refresh() {
        Task { try? await store.refresh() }
    }

    @ViewBuilder private func screenshots(_ detail: RequestDetailPresentation) -> some View {
        if case let .buildCheck(value) = detail.record?.submission.answer {
            let ids = value.checks.flatMap(\.attachmentIds)
            ForEach(ids.indices, id: \.self) { index in
                if let digest = try? ContentDigest(ids[index].stringValue) {
                    ReceiptScreenshot(
                        digest: digest,
                        drafts: store.engine.drafts,
                        transport: transport
                    )
                    .id(digest)
                }
            }
        }
    }

    private func history(_ detail: RequestDetailPresentation) -> some View {
        let compared = files != nil && detail.original != nil
        let history = compared ? request.clarificationsOutsideVersions : detail.history
        return ForEach(history.indices, id: \.self) { index in
            let item = history[index]
            if item.reply != nil || detail.status != .reply {
                VStack(alignment: .leading, spacing: 8) {
                    QuestionLines(question: item.question)
                    if let reply = item.reply, let text = detail.visibleText(of: reply) {
                        Text(text)
                    }
                }
            }
        }
    }

    @ViewBuilder private func attachments(_ card: DecisionCardPresentation) -> some View {
        let original = card.request
        let samples = original.receiptSamples
        if !original.evidence.attachments.isEmpty {
            Text("Evidence").sectionLabelStyle()
        }
        ForEach(samples.indices, id: \.self) { index in
            let sample = samples[index]
            Text(sample.label).font(Appearance.section)
            ReviewSample(
                request: original,
                item: sample.item,
                sample: original.sample(for: sample.item),
                title: sample.label,
                store: files,
                session: nil,
                writable: false
            )
        }
        if !original.blinded {
            if original.reviewsVisually, let files {
                let submitted = detail.record?.submission.answer
                let draft: VisualDraft? = if case let .choice(answer) = submitted {
                    VisualDraft(answer)
                } else {
                    nil
                }
                ComparisonReview(request: original, attachments: files, writable: false,
                                 draft: draft, save: { _ in }, viewport: .constant(DraftViewport()),
                                 receipt: true, transport: transport)
            }
            ChoiceEvidenceSection(layout: card.evidence) {
                evidence(original, $0)
            }
            SupplementaryEvidenceSection(items: card.evidence.supplementary) {
                evidence(original, $0)
            }
        }
    }

    @ViewBuilder private func footer(_ detail: RequestDetailPresentation) -> some View {
        let replaced = detail.status == .replaced
            && store.cache.requests[request.identity.requestId] == request
        let retry = replaced && lookupFailed
        let target = replaced && !lookupFailed
            ? replacement.flatMap { store.cache.requests[$0] == nil ? nil : $0 } : nil
        ReceiptFooterBar(
            wide: detail.card?.attachedSize(ear: 0).body == .wide, canChange: detail.canChange,
            retry: retry, target: target, change: change, attempt: { attempt += 1 },
            replace: replace
        )
    }

    private func load(_ detail: RequestDetailPresentation) async {
        if detail.original == nil {
            let result = try? await detail.loadOriginal(for: request, drafts: store.engine.drafts,
                                                        transport: transport)
            if !Task.isCancelled {
                revision = result
            }
        }
        saved = self.detail.savedDrafts(for: request, drafts: store.engine.drafts)
        guard detail.status == .replaced else { return }
        guard let transport else {
            replacement = nil
            lookupFailed = false
            return
        }
        do {
            let result = try await NotificationRouteResolver.replacement(
                for: request, cache: store.cache, transport: transport
            )
            if !Task.isCancelled {
                replacement = result?.identity.requestId
                lookupFailed = result == nil
            }
        } catch {
            if !Task.isCancelled {
                replacement = nil
                lookupFailed = true
            }
        }
    }
}

extension ReceiptContent {
    private func answerImage(
        _ detail: RequestDetailPresentation
    ) -> (item: Attachment, media: PresentMedia)? {
        guard let original = detail.original, !original.blinded, original.reviewsVisually,
              let selected = detail.record?.submission.answer.choiceId,
              case let .choice(spec) = original.interaction,
              let choice = spec.candidate(selected) else { return nil }
        for id in choice.attachmentIds {
            let item = original.evidence.attachments.first { $0.id == id }
            guard let item, item.mediaType.hasPrefix("image/") else { continue }
            if case let .present(media) = item.availability {
                return (item, media)
            }
        }
        return nil
    }

    private func answerCard(
        _ detail: RequestDetailPresentation, files: AttachmentStore?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ReceiptHeadline(detail: detail)
                Spacer(minLength: 0)
                if let image = answerImage(detail), let files {
                    RowThumbnail(media: image.media, files: files, side: Appearance.answerThumbnail)
                        .id(image.media.digest)
                        .opensImage(image.item.accessibleDescription,
                                    source: .media(image.media, files), item: image.item)
                }
            }
            if let record = detail.record, let status = detail.delivery {
                let saved = Text("Saved \(record.answeredAt.date.inboxTimestamp)").monospacedDigit()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { saved; Text("·"); delivery(status) }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) { saved; delivery(status) }
                }
                .font(Appearance.metadata).foregroundStyle(palette.metadata)
            } else if detail.status.needsRefresh {
                checkAgain
            }
            ReceiptFacts(detail: detail, files: self.files)
            if detail.status == .reply {
                StopWaitingButton(store: store, request: request)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.selection, in: .rect(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder private func delivery(_ status: InboxStatus) -> some View {
        switch status {
        case .received:
            Label {
                Text("Agent received")
                    .foregroundStyle(scheme == .dark ? palette.received : palette.text)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(palette.received)
            }
        case .unknown:
            if let info = status.unconfirmedDelivery {
                let unconfirmed = Label(info.label, systemImage: info.symbol)
                ViewThatFits(in: .horizontal) {
                    HStack { unconfirmed; checkAgain }.fixedSize()
                    VStack(alignment: .leading) { unconfirmed; checkAgain }
                }
            }
        case .agent: Label("Waiting for agent", systemImage: "clock")
        default: Text(status.rawValue)
        }
    }

    private var checkAgain: some View {
        Button("Check again", action: refresh).buttonStyle(.plain).foregroundStyle(Color.meatbox)
            .contentShape(Rectangle())
    }
}

struct ReceiptHeadline: View {
    let detail: RequestDetailPresentation
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(detail.heading).font(Appearance.metadata).foregroundStyle(palette.metadata)
                .accessibilityAddTraits(.isHeader)
            if let first = detail.facts.first {
                Text(verbatim: first).font(Appearance.question).lineSpacing(2)
            }
        }
    }
}

struct ReceiptFacts: View {
    let detail: RequestDetailPresentation
    let files: AttachmentStore?

    var body: some View {
        ForEach(detail.facts.indices.dropFirst(), id: \.self) { index in
            Text(verbatim: detail.facts[index])
        }
        if let answer = detail.record?.submission.answer {
            ForEach(answer.replyAttachments, id: \.digest) { file in
                ReplyFileLabel(file: file, files: files)
            }
        }
        if !detail.localFacts.isEmpty {
            let waiting = detail.status == .waitingForMac
            Label(waiting ? detail.status.rawValue : "On this device", systemImage: "clock")
                .font(Appearance.section)
            ForEach(detail.localFacts.indices, id: \.self) { index in
                Text(verbatim: detail.localFacts[index])
            }
        }
    }
}

struct ReceiptTerms: View {
    let request: DecisionRequest
    let detail: RequestDetailPresentation

    var body: some View {
        if detail.status != detail.delivery, detail.status != .unavailable {
            StatusPill(status: detail.status)
            if [.cancelled, .expired, .replaced, .handled].contains(detail.status) {
                let time = detail.status == .expired ? request.revision.expiresAt ??
                    request.revision.updatedAt : request.revision.updatedAt
                let verb = detail.status == .expired ? "Expired" : "Closed"
                Text("\(verb) \(time.date.inboxTimestamp)").font(Appearance.metadata)
                    .monospacedDigit()
            }
        }
        if let conflict = detail.conflict {
            NotSentNotice(code: conflict)
        }
        if let original = detail.original {
            let kind = InteractionKind(original.interaction)
            let expiry = kind == .permission ? nil : original.revision.expiresAt
            if let expiry, detail.status != .expired {
                Label("Expires \(expiry.date.inboxTimestamp)", systemImage: "clock")
                    .monospacedDigit()
            }
            DecisionTerms(request: original)
            DecisionBackground(request: original)
        }
    }
}
