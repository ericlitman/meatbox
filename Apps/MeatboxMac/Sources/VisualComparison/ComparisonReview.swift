import MeatboxCore
import SwiftUI

struct PairBudgetMeasurements: PreferenceKey {
    struct Value: Equatable {
        var firstOptionMaxY: CGFloat = 0
        var imageHeight: CGFloat = 0
        var notesHeight: CGFloat = 0
    }

    static let defaultValue = Value()

    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.firstOptionMaxY = max(value.firstOptionMaxY, next.firstOptionMaxY)
        value.imageHeight = max(value.imageHeight, next.imageHeight)
        value.notesHeight = max(value.notesHeight, next.notesHeight)
    }
}

struct ComparisonReview: View {
    let request: DecisionRequest
    let attachments: AttachmentStore
    let writable: Bool
    let draft: VisualDraft?
    let save: (VisualDraft) -> Void
    @Binding var viewport: DraftViewport
    var replyText: String?
    var replyAttachments: [ReplyAttachment] = []
    var offer: (AnswerPayload?) -> Void = { _ in }
    var order: ([String]) -> Void = { _ in }
    var receipt = false
    var transport: HTTPInboxTransport?
    var ask: (@MainActor (AskBackComposerModel) -> Void)?

    private var annotations: VisualAnnotationStore? {
        guard var annotations = VisualAnnotationStore(request: request) else { return nil }
        if let draft {
            annotations.restore(draft)
            if let chosen = annotations.selectedChoiceId {
                annotations.inspect(chosen)
            }
        }
        return annotations
    }

    var body: some View {
        if let annotations {
            ReviewBody(request: request, annotations: annotations, attachments: attachments,
                       writable: writable, draft: draft, save: save, viewport: $viewport,
                       replyText: replyText, replyAttachments: replyAttachments,
                       offer: offer, order: order, receipt: receipt,
                       transport: transport, ask: ask)
                .id(DraftOwner(accountId: request.authority.recipientId,
                               requestId: request.identity.requestId,
                               attachments: ObjectIdentifier(attachments)))
        }
    }
}

private struct ReviewBody: View {
    let request: DecisionRequest
    let writable: Bool
    let draft: VisualDraft?
    let save: (VisualDraft) -> Void
    @Binding var viewport: DraftViewport
    let replyText: String?
    let replyAttachments: [ReplyAttachment]
    let receipt: Bool
    let transport: HTTPInboxTransport?
    let ask: (@MainActor (AskBackComposerModel) -> Void)?
    let offer: (AnswerPayload?) -> Void
    let order: ([String]) -> Void
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady
    @State private var review: VisualReview
    @State private var now = Date()
    @State private var pairBudget = PairBudgetMeasurements.Value()
    @State private var newestPairBudget = PairBudgetMeasurements.Value()
    @State private var history: [DecisionRequest] = []
    @State private var historyFailed = false
    @State private var historyAttempt = 0
    @Environment(\.readerHeight) private var readerHeight

    init(
        request: DecisionRequest, annotations: VisualAnnotationStore,
        attachments: AttachmentStore, writable: Bool, draft: VisualDraft?,
        save: @escaping (VisualDraft) -> Void, viewport: Binding<DraftViewport>,
        replyText: String?, replyAttachments: [ReplyAttachment],
        offer: @escaping (AnswerPayload?) -> Void,
        order: @escaping ([String]) -> Void, receipt: Bool,
        transport: HTTPInboxTransport?,
        ask: (@MainActor (AskBackComposerModel) -> Void)?
    ) {
        self.request = request
        self.writable = writable
        self.draft = draft
        self.save = save
        _viewport = viewport
        self.replyText = replyText
        self.replyAttachments = replyAttachments
        self.offer = offer
        self.order = order
        self.receipt = receipt
        self.transport = transport
        self.ask = ask
        _review = State(initialValue: VisualReview(annotations: annotations,
                                                   attachments: attachments,
                                                   viewport: viewport.wrappedValue))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if review.annotations.manifest != nil {
                ManifestInspector(review: review, showCaption: receipt)
            }
            alignment.font(Appearance.metadata)
            if historyFailed {
                HStack {
                    Label("Earlier versions unavailable", systemImage: "exclamationmark.triangle")
                    Button("Retry") { historyAttempt += 1 }
                }
            }
            if !review.frames.isEmpty {
                if receipt {
                    receiptEvidence
                } else {
                    PlatformComparison(review: review,
                                       availablePairHeight: availablePairHeight)
                    if let earlier = review.versions.earlier {
                        EarlierVersionActions(review: review, version: earlier)
                    } else if review.isBeforeAfter {
                        ForEach(review.choices.indices, id: \.self) { index in
                            choiceOption(at: index)
                        }
                    }
                }
            }
            if !receipt, !review.isBeforeAfter {
                let extras = review.extraChoices
                ForEach(extras.indices, id: \.self) { index in
                    ChoiceButton(review: review, choice: extras[index])
                }
            }
            if editable || !receipt {
                ReviewFooter(review: review)
            }
        }
        .id(ObjectIdentifier(review))
        .onChange(of: review.viewport) { _, next in
            guard editable, !review.zoom.dragging else { return }
            persist(next)
        }
        .onChange(of: review.zoom.dragging) {
            if editable, !review.zoom.dragging {
                persist(review.viewport)
            }
        }
        .onChange(of: editable, initial: true) { review.editable = editable }
        .onChange(of: ask != nil, initial: true) { _, accepts in
            review.acceptsMarks = accepts
            if !accepts {
                review.tool = nil
            }
        }
        .onChange(of: review.outgoing) { _, message in
            guard let message else { return }
            review.outgoing = nil
            ask?(message)
        }
        .onChange(of: offered.flatMap { try? $0.canonicalBytes() }, initial: true) {
            offer(offered)
        }
        .onChange(of: review.displayedChoiceIds, initial: true) { _, ids in order(ids) }
        .onChange(of: review.annotations.draft) { _, draft in
            if editable {
                save(draft)
            }
        }
        .onChange(of: draft) { _, draft in
            guard let draft = draft ?? VisualAnnotationStore(request: request)?.draft,
                  draft != review.annotations.draft else { return }
            review.annotations.restore(draft)
        }
        .onPreferenceChange(PairBudgetMeasurements.self) { pairBudget = $0 }
        .onChange(of: pairBudget) {
            if review.versions.earlier == nil {
                newestPairBudget = pairBudget
            }
        }
        .task(id: request.revision.expiresAt) {
            now = Date()
            guard let deadline = request.revision.expiresAt?.date else { return }
            while now < deadline {
                try? await Task.sleep(for: .seconds(deadline.timeIntervalSince(now)))
                guard !Task.isCancelled else { return }
                now = Date()
            }
            review.annotations.endNoteEdit()
        }
        .onChange(of: request, initial: true) {
            if !review.annotations.reviews(request) {
                var annotations = review.annotations
                annotations.revise(request)
                review = VisualReview(annotations: annotations, attachments: review.attachments)
                review.editable = editable
                review.acceptsMarks = ask != nil
            }
            if !review.accepts(request) {
                review.annotations.endNoteEdit()
            }
            review.versions.load(request.versions(from: history))
        }
        .task(id: HistoryKey(request: request, attempt: historyAttempt)) { await loadHistory() }
        .task(id: heavyAttachmentsReady ? request : nil) {
            guard heavyAttachmentsReady else { return }
            await review.verify()
        }
    }

    private struct HistoryKey: Equatable {
        let request: DecisionRequest
        let attempt: Int
    }

    private func loadHistory() async {
        guard review.isBeforeAfter, request.revision.revision > 1 else { return }
        do {
            guard let transport else { throw URLError(.notConnectedToInternet) }
            let loaded = try await transport.revisions(request.identity.requestId)
            guard !Task.isCancelled else { return }
            history = loaded
            historyFailed = false
            review.versions.load(request.versions(from: loaded))
        } catch {
            if !Task.isCancelled {
                historyFailed = true
            }
        }
    }

    private func persist(_ next: DraftViewport) {
        var next = next
        next.scrollAnchor = viewport.scrollAnchor
        viewport = next
    }

    private var offered: AnswerPayload? {
        guard editable, let answer = review.answer(replyText: replyText,
                                                   files: replyAttachments)
        else { return nil }
        return request.validReply(.choice(answer))
    }

    private var editable: Bool {
        writable && (review.accepts(request, at: now) || request.revision.state == .answered)
    }

    private var availablePairHeight: CGFloat? {
        let reserved = newestPairBudget.firstOptionMaxY - newestPairBudget.imageHeight
            - newestPairBudget.notesHeight
        guard readerHeight > 0, reserved > 0 else { return nil }
        return readerHeight - reserved
    }

    @ViewBuilder private func choiceOption(at index: Int) -> some View {
        let choice = review.choices[index]
        if index == 0 {
            ChoiceButton(review: review, choice: choice)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: PairBudgetMeasurements.self,
                            value: .init(firstOptionMaxY: proxy.frame(in: .named("readerContent"))
                                .maxY)
                        )
                    }
                }
        } else {
            ChoiceButton(review: review, choice: choice)
        }
    }

    @ViewBuilder private var alignment: some View {
        switch review.alignment {
        case .exactMatch: EmptyView()
        case .scaledSameAspect:
            Label("Different pixel sizes · same aspect ratio", systemImage: "aspectratio")
        case let .mismatchedDimensions(details):
            let sizes = details.map { "\($0.label) \($0.widthPx)×\($0.heightPx)" }
            Label("Different aspect ratios · \(sizes.joined(separator: ", "))",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
    }
}

extension ReviewBody {
    @ViewBuilder private var receiptEvidence: some View {
        let frames = review.frames
        let selected = frames.firstIndex(where: review.chosen)
        let flips = review.isPairFlipMode
        let index = flips ? review.displayedIndex : selected ?? 0
        let lead = frames[index]
        let visible = flips ? review.flipFrames : [lead]
        VStack(alignment: .leading, spacing: 8) {
            ComparisonCanvas(review: review, frame: lead, fixedHeight: Appearance.evidenceHeight,
                             allowDoubleTap: !flips,
                             onFlip: flips ? { review.flipPairSide() } : nil,
                             onOpen: flips ? nil : { review.open(index) })
                .overlay(alignment: .bottomTrailing) {
                    HStack(spacing: 8) {
                        #if os(macOS)
                            ZoomControls(zoom: review.zoom)
                                .background(.regularMaterial, in: Capsule())
                        #endif
                        Button("Inspect", systemImage: "arrow.up.left.and.arrow.down.right") {
                            review.open(index)
                        }
                        .labelStyle(.iconOnly).buttonStyle(ReaderButton(row: true))
                        .help("Inspect image")
                        .background(.regularMaterial, in: Circle()).clipShape(.circle)
                    }.padding(8)
                }
            if flips, review.versions.all.count > 1 {
                BeforeAfterSwitch(review: review)
            }
            VersionNotes(review: review)
            CandidatePicker(review: review, frame: lead)
            if review.chosen(lead) {
                Label("Your choice · \(lead.label)", systemImage: "checkmark.circle.fill")
                    .font(Appearance.metadata).foregroundStyle(Color.meatbox)
            } else {
                Text(lead.label).font(Appearance.metadata)
            }
            if let source = review.activeSource(lead) {
                let count = review.annotations.pins(for: source).count
                if count > 0 {
                    Label(count == 1 ? "1 pin" : "\(count) pins", systemImage: "mappin")
                        .font(Appearance.metadata).foregroundStyle(Appearance.detail)
                }
            }
            if frames.count > 1 {
                Text("Other options").sectionLabelStyle().padding(.top, 12)
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(frames.indices, id: \.self) { other in
                            if other != index {
                                otherOption(frames[other], at: other, answered: selected != nil)
                            }
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: Appearance.measure)
        .task(id: heavyAttachmentsReady && !review.inspecting ? review.rasters(visible) : nil) {
            guard heavyAttachmentsReady, !review.inspecting else { return }
            await review.prepare(visible)
        }
        .inspection(review, ready: heavyAttachmentsReady)
    }

    private func otherOption(_ frame: VisualFrame, at index: Int, answered: Bool) -> some View {
        Button { review.open(index) } label: {
            ReceiptAlternative(label: frame.label, media: frame.media, files: review.attachments)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(review.chosen(frame) || !answered ?
            frame.label : "\(frame.label), not chosen")
    }
}

struct ReceiptAlternative: View {
    let label: String
    let media: PresentMedia?
    let files: AttachmentStore?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let media, let files {
                RowThumbnail(media: media, files: files, side: 72, height: 96)
                    .id(media.digest)
            } else {
                Image(systemName: "photo").frame(width: 72, height: 96)
            }
            Text(label).font(Appearance.metadata).foregroundStyle(Appearance.detail)
        }
    }
}
