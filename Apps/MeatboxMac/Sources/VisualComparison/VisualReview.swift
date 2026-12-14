import MeatboxCore
import SwiftUI

struct VisualFrame: Equatable {
    let label: String
    let attachment: Attachment?
    let sources: [VisualSource]

    var media: PresentMedia? {
        guard attachment?.mediaType.hasPrefix("image/") == true,
              case let .present(media) = attachment?.availability else { return nil }
        return media
    }
}

@MainActor @Observable
final class VisualReview {
    var annotations: VisualAnnotationStore
    let attachments: AttachmentStore
    let cache: VerifiedImageCache<VerifiedImage>
    var zoom = 1.0
    var focus = NormalizedPoint.center
    var actualPixels = false
    var annotating = false
    var editable = false
    var baseline = false
    var peeking = false
    var frameIndex = 0
    var pairKey: Data?

    init(annotations: VisualAnnotationStore, attachments: AttachmentStore) {
        self.annotations = annotations
        self.attachments = attachments
        cache = VerifiedImageCache(verifier: { media in
            try await VerifiedImage.verify(media, from: attachments)
        }, loader: { media, limit in
            try await VerifiedImage.load(media, maxPixelSize: limit, from: attachments)
        })
        pairKey = annotations.manifest?.visiblePairs.first.map { Data($0.id.utf8) }
    }

    var choices: [Choice] {
        annotations.spec.choices
    }

    func choice(for source: VisualSource) -> Choice? {
        annotations.spec.candidate(source.candidateId)
    }

    var pair: ComparisonPair? {
        annotations.manifest?.pairs.first { Data($0.id.utf8) == pairKey }
    }

    var pairOptions: [ComparisonPair] {
        guard let manifest = annotations.manifest else { return [] }
        let visible = Set(manifest.visiblePairs.map { Data($0.id.utf8) })
        return manifest.pairs.filter { pair in
            let key = Data(pair.id.utf8)
            return key == pairKey || visible.contains(key)
        }
    }

    func show(pair: ComparisonPair?) {
        annotations.endNoteEdit()
        pairKey = pair.map { Data($0.id.utf8) }
        frameIndex = 0
        baseline = false
        peeking = false
        zoom = 1
        focus = .center
    }

    var frames: [VisualFrame] {
        (pair.map { pairFrames($0) } ?? []) + candidateFrames
    }

    private func pairFrames(_ pair: ComparisonPair) -> [VisualFrame] {
        [frame("Before", id: pair.beforeAttachmentId), frame("After", id: pair.afterAttachmentId)]
    }

    private var manifestFrames: [VisualFrame] {
        annotations.manifest?.pairs.flatMap { pairFrames($0) } ?? []
    }

    private var candidateFrames: [VisualFrame] {
        let paired = Set((annotations.spec.comparisonManifest?.pairs ?? []).flatMap {
            [$0.beforeAttachmentId, $0.afterAttachmentId].compactMap(\.self)
        })
        var framed: Set<AttachmentId> = []
        return choices.flatMap { choice in
            let ids = choice.attachmentIds.filter { !paired.contains($0) }
            return ids.compactMap { id -> VisualFrame? in
                guard framed.insert(id).inserted else { return nil }
                let owners = choices.filter { $0.attachmentIds.contains(id) }.map(\.label)
                let suffix = ids.count == 1 ? "" : " · \(id.stringValue)"
                return frame(owners.joined(separator: " / ") + suffix, id: id)
            }
        }
    }

    var flipFrames: [VisualFrame] {
        let frames = frames
        guard let first = frames.first else { return [] }
        return viewedIndex == 0 ? [first] : [first, frames[viewedIndex]]
    }

    var viewedIndex: Int {
        frames.indices.contains(frameIndex) ? frameIndex : 0
    }

    var displayedIndex: Int {
        baseline || peeking ? 0 : viewedIndex
    }

    var verified: Bool {
        let present = Set(annotations.evidence.attachments.compactMap { attachment in
            if case .present = attachment.availability, attachment.mediaType.hasPrefix("image/") {
                attachment.id
            } else {
                nil
            }
        })
        let ids = annotations.manifest?.pairs.flatMap {
            [$0.beforeAttachmentId, $0.afterAttachmentId].compactMap(\.self)
        } ?? []
        return ids.allSatisfy { !present.contains($0) || cache.settled($0) }
    }

    var needsCoverage: Bool {
        annotations.manifest != nil && !verified
    }

    func frame(_ label: String, id: AttachmentId?) -> VisualFrame {
        let attachment = annotations.evidence.attachments.first { $0.id == id }
        let sources = id.map { key in
            choices.compactMap { annotations.source(candidateId: $0.id, attachmentId: key) }
        } ?? []
        return VisualFrame(label: label, attachment: attachment, sources: sources)
    }

    func activeSource(_ frame: VisualFrame) -> VisualSource? {
        let viewed = annotations.viewedCandidateId
        return frame.sources.first { source in
            viewed?.utf8.elementsEqual(source.candidateId.utf8) == true
        } ?? frame.sources.first
    }

    func edits(_ displayed: [VisualFrame]) -> Bool {
        let active = displayed.compactMap { activeSource($0) }
        switch annotations.editor {
        case let .candidate(source): return active.contains(source)
        case let .pin(number):
            return active.contains { source in
                annotations.pins(for: source).contains { $0.number == number }
            }
        case nil: return false
        }
    }

    func inspect(_ index: Int) {
        guard frames.indices.contains(index) else { return }
        annotations.endNoteEdit()
        if let id = activeSource(frames[index])?.candidateId {
            annotations.inspect(id)
        }
        baseline = false
        frameIndex = index
    }

    func toggleBaseline() {
        annotations.endNoteEdit()
        baseline.toggle()
    }

    func peek(_ held: Bool) {
        guard held != peeking else { return }
        annotations.endNoteEdit()
        peeking = held
    }

    func accepts(_ request: DecisionRequest, at now: Date = Date()) -> Bool {
        annotations.accepts(request, at: now)
    }

    func reset() {
        zoom = 1
        focus = .center
        actualPixels = false
    }

    func zoomOut() {
        zoom = max(1, zoom / 2)
        if zoom == 1, !actualPixels {
            focus = .center
        }
    }

    func canSelect(_ choice: Choice) -> Bool {
        annotations.canSelect(choice.id) && !(choice.requiresFullCoverage == true && needsCoverage)
    }

    var answer: ChoiceAnswer? {
        if let choice = annotations.selectedChoice, !canSelect(choice) {
            return nil
        }
        return annotations.answer()
    }

    func image(for frame: VisualFrame) -> VerifiedImage? {
        frame.attachment.flatMap { cache.images[$0.id] }
    }

    func failed(_ frame: VisualFrame) -> Bool {
        frame.attachment.map { cache.failed.contains($0.id) } ?? false
    }

    private func updateAvailability() {
        annotations.manifest?.setUnavailable(cache.unverified)
        if pairKey == nil, let first = annotations.manifest?.visiblePairs.first {
            show(pair: first)
        }
    }

    func prepare(_ visible: [VisualFrame]) async {
        cache.retain(only: Set(visible.compactMap { $0.attachment?.id }))
        for frame in visible {
            guard !Task.isCancelled else { return }
            guard let id = frame.attachment?.id, let media = frame.media else { continue }
            await cache.load(id, media: media)
            updateAvailability()
        }
    }

    func verify() async {
        for frame in manifestFrames {
            guard !Task.isCancelled else { return }
            guard let id = frame.attachment?.id, let media = frame.media else { continue }
            await cache.verify(id, media: media)
            updateAvailability()
        }
    }

    var alignment: ComparisonAlignmentAnalyzer.Alignment {
        let sizes = frames.compactMap { frame -> ComparisonAlignmentAnalyzer.Item? in
            guard let attachment = frame.attachment else { return nil }
            if let size = cache.dimensions[attachment.id] {
                return .init(label: frame.label, widthPx: UInt32(size.width),
                             heightPx: UInt32(size.height))
            }
            guard let width = attachment.widthPx,
                  let height = attachment.heightPx else { return nil }
            return .init(label: frame.label, widthPx: width, heightPx: height)
        }
        return ComparisonAlignmentAnalyzer.analyze(sizes)
    }
}

struct ComparisonReview: View {
    let request: DecisionRequest
    let attachments: AttachmentStore
    let writable: Bool
    let draft: VisualDraft?
    let save: (VisualDraft) -> Void
    let onSend: (ChoiceAnswer) -> Void
    let onAskBack: () -> Void
    var offer: (AnswerPayload?) -> Void = { _ in }

    private var annotations: VisualAnnotationStore? {
        guard var annotations = VisualAnnotationStore(request: request) else { return nil }
        if let draft {
            annotations.restore(draft)
        }
        return annotations
    }

    var body: some View {
        if let annotations {
            ReviewBody(request: request, annotations: annotations, attachments: attachments,
                       writable: writable, draft: draft, save: save, onSend: onSend,
                       onAskBack: onAskBack, offer: offer)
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
    let onSend: (ChoiceAnswer) -> Void
    let onAskBack: () -> Void
    let offer: (AnswerPayload?) -> Void
    @State private var review: VisualReview
    @State private var now = Date()

    init(
        request: DecisionRequest, annotations: VisualAnnotationStore,
        attachments: AttachmentStore, writable: Bool, draft: VisualDraft?,
        save: @escaping (VisualDraft) -> Void, onSend: @escaping (ChoiceAnswer) -> Void,
        onAskBack: @escaping () -> Void, offer: @escaping (AnswerPayload?) -> Void
    ) {
        self.request = request
        self.writable = writable
        self.draft = draft
        self.save = save
        self.onSend = onSend
        self.onAskBack = onAskBack
        self.offer = offer
        _review = State(initialValue: VisualReview(annotations: annotations,
                                                   attachments: attachments))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if review.annotations.manifest != nil {
                ManifestInspector(review: review, onAskBack: onAskBack)
            }
            alignment
            if !review.frames.isEmpty {
                PlatformComparison(review: review)
                ZoomControls(review: review)
            }
            let extras = extraChoices
            ForEach(extras.indices, id: \.self) { index in
                ChoiceButton(review: review, choice: extras[index])
            }
            ReviewFooter(review: review, request: request, onSend: onSend)
        }
        .id(ObjectIdentifier(review))
        .onChange(of: editable, initial: true) { review.editable = editable }
        .onChange(of: editable ? review.answer.map(AnswerPayload.choice) : nil, initial: true) {
            offer($1)
        }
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
        .task(id: request) {
            if !review.annotations.reviews(request) {
                var annotations = review.annotations
                annotations.revise(request)
                review = VisualReview(annotations: annotations, attachments: review.attachments)
                review.editable = editable
            }
            if !review.accepts(request) {
                review.annotations.endNoteEdit()
            }
            await review.verify()
        }
    }

    private var editable: Bool {
        writable && (review.accepts(request, at: now) || request.revision.state == .answered)
    }

    private var extraChoices: [Choice] {
        let framed = review.frames.flatMap(\.sources).map(\.candidateId)
        return review.choices.filter { choice in
            !framed.contains { $0.utf8.elementsEqual(choice.id.utf8) }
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
