import MeatboxCore
import SwiftUI

struct ReceiptContent<EvidenceView: View>: View {
    let request: DecisionRequest
    let store: InboxStore
    let transport: HTTPInboxTransport?
    let files: AttachmentStore?
    let conversation: ConversationLink
    let change: () -> Void
    let replace: (RequestId) -> Void
    @ViewBuilder let evidence: (DecisionRequest, Attachment) -> EvidenceView
    var measure: (CGFloat) -> Void = { _ in }
    @Environment(\.colorScheme) private var scheme
    @State private var revision: DecisionRequest?
    @State private var replacement: RequestId?
    @State private var lookupFailed = false
    @State private var saved: [RecoveredDraft] = []
    @State private var attempt = 0
    @State private var wide = false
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
        ScrollView {
            let columns = wide && request.reviewsVisually
            let layout = columns ? AnyLayout(HStackLayout(alignment: .top, spacing: 24)) :
                AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
            layout {
                VStack(alignment: .leading, spacing: 20) {
                    if let original = detail.original {
                        IdentityHeader(request: original, conversation: conversation,
                                       showDirection: false)
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            ProjectLine(request: request)
                            conversation
                            Text("Original options unavailable")
                            Button("Retry") { attempt += 1 }
                        }
                    }
                    if detail.status != detail.delivery, detail.status != .unavailable {
                        StatusPill(status: detail.status)
                        if detail.status.section == .answeredAndClosed {
                            let time = detail.status == .expired ? request.revision.expiresAt ??
                                request.revision.updatedAt : request.revision.updatedAt
                            Text(time.date.inboxTimestamp).font(Appearance.metadata)
                                .monospacedDigit()
                        }
                    }
                    answerCard(detail, files: columns ? nil : files)
                    if let conflict = detail.conflict {
                        NotSentNotice(code: conflict)
                    }
                    ForEach(saved) { item in
                        DisclosureGroup("Saved draft · Revision \(item.draft.baseRevision)") {
                            let lines = (item.request ?? request).recoveryLines(item.draft)
                            ForEach(lines.indices, id: \.self) { Text(verbatim: lines[$0]) }
                        }
                    }
                    if store.failure != nil {
                        SyncBanner(store: store, refresh: refresh)
                    }
                    screenshots(detail)
                    history(detail)
                    if !detail.options.isEmpty {
                        OptionsGroup(options: detail.options, local: detail.record == nil)
                    }
                    ProjectMuteButton(store: store, project: request.identity.projectId)
                        .foregroundStyle(Color.meatbox)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let original = detail.original, !original.evidence.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        attachments(original)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Appearance.inset)
            .padding(.top, 8).padding(.bottom, 24)
            .font(Appearance.body)
            .readerTypography(scheme)
            .textSelection(.enabled)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measure($0) }
        }
        #if os(iOS)
        .modifier(ProjectTitle(request: request))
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
        ForEach(detail.history.indices, id: \.self) { index in
            let item = detail.history[index]
            if item.reply != nil || detail.status != .reply {
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.question.text).fontWeight(.medium)
                    if let reply = item.reply {
                        Text(reply.text)
                    }
                }
            }
        }
    }

    @ViewBuilder private func attachments(_ original: DecisionRequest) -> some View {
        let samples = original.receiptSamples
        if !original.evidence.attachments.isEmpty {
            Text("Evidence").sectionLabelStyle()
        }
        ForEach(samples.indices, id: \.self) { index in
            let sample = samples[index]
            Text(sample.label).font(Appearance.section)
            ReviewSample(item: sample.item, sample: original.sample(for: sample.item),
                         title: sample.label, store: files, session: nil, writable: false)
        }
        if !original.blinded {
            let ids = Set(samples.map(\.item.attachmentId)).union(compared(original))
            if original.reviewsVisually, let files {
                let submitted = detail.record?.submission.answer
                let draft: VisualDraft? = if case let .choice(answer) = submitted {
                    VisualDraft(answer)
                } else {
                    nil
                }
                ComparisonReview(request: original, attachments: files, writable: false,
                                 draft: draft, save: { _ in }, viewport: .constant(DraftViewport()),
                                 receipt: true)
            }
            let items = original.evidence.attachments.filter { !ids.contains($0.id) }
            ForEach(items, id: \.contentKey) { item in
                if case let .choice(spec) = original.interaction {
                    ForEach(spec.choices.filter { $0.attachmentIds.contains(item.id) }, id: \.id) {
                        Text($0.label).font(Appearance.section)
                    }
                }
                evidence(original, item).id(item.contentKey)
            }
        }
    }

    private func compared(_ original: DecisionRequest) -> [AttachmentId] {
        guard files != nil, original.reviewsVisually, case let .choice(spec) = original.interaction
        else { return [] }
        let paired = spec.comparisonManifest?.pairs.flatMap {
            [$0.beforeAttachmentId, $0.afterAttachmentId].compactMap(\.self)
        } ?? []
        let images = Set(original.evidence.attachments.filter {
            $0.mediaType.hasPrefix("image/")
        }.map(\.id))
        return (paired + spec.choices.flatMap(\.attachmentIds)).filter(images.contains)
    }

    @ViewBuilder private func footer(_ detail: RequestDetailPresentation) -> some View {
        let replaced = detail.status == .replaced
            && store.cache.requests[request.identity.requestId] == request
        let retry = replaced && lookupFailed
        let target = replaced && !lookupFailed
            ? replacement.flatMap { store.cache.requests[$0] == nil ? nil : $0 } : nil
        let action = Group {
            if detail.canChange {
                Button("Change answer", action: change)
            }
            if retry {
                Button("Retry replacement") { attempt += 1 }
            } else if let target {
                Button("View replacement") { replace(target) }
            }
        }
        #if os(macOS)
            HStack {
                Spacer()
                action.buttonStyle(SecondaryAction(tinted: true))
            }
            .padding(.horizontal, Appearance.inset).frame(height: 52)
            .background(palette.coloredStatus ? .black : Color(nsColor: .windowBackgroundColor))
            .overlay(alignment: .top) { ReaderDivider() }
        #else
            if detail.canChange || retry || target != nil {
                HStack {
                    Spacer()
                    action.buttonStyle(.bordered).controlSize(.large).tint(Color.meatbox)
                }
                .padding(.horizontal, Appearance.inset).padding(.vertical, 8)
                .background(.bar)
            }
        #endif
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
            lookupFailed = true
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
    private func thumbnail(_ detail: RequestDetailPresentation) -> PresentMedia? {
        guard let original = detail.original, !original.blinded, original.reviewsVisually,
              let selected = detail.record?.submission.answer.choiceId,
              case let .choice(spec) = original.interaction,
              let choice = spec.candidate(selected) else { return nil }
        for id in choice.attachmentIds {
            let item = original.evidence.attachments.first { $0.id == id }
            guard let item, item.mediaType.hasPrefix("image/") else { continue }
            if case let .present(media) = item.availability {
                return media
            }
        }
        return nil
    }

    private func answerCard(
        _ detail: RequestDetailPresentation, files: AttachmentStore?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(detail.heading).font(Appearance.metadata).foregroundStyle(palette.metadata)
                        .accessibilityAddTraits(.isHeader)
                    if let first = detail.facts.first {
                        Text(verbatim: first).font(Appearance.question).lineSpacing(2)
                    }
                }
                Spacer(minLength: 0)
                if let thumbnail = thumbnail(detail), let files {
                    RowThumbnail(media: thumbnail, files: files, side: Appearance.answerThumbnail)
                        .id(thumbnail.digest)
                }
            }
            ForEach(detail.facts.indices.dropFirst(), id: \.self) { index in
                Text(verbatim: detail.facts[index])
            }
            if !detail.localFacts.isEmpty {
                Label("On this device", systemImage: "clock").font(Appearance.section)
                ForEach(detail.localFacts.indices, id: \.self) { index in
                    Text(verbatim: detail.localFacts[index])
                }
            }
            if let disclosure = detail.disclosure {
                Label(disclosure, systemImage: "info.circle").font(.footnote)
                    .foregroundStyle(Appearance.detail)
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
