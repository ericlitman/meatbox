import MeatboxCore
import SwiftUI

struct VisualFrame: Equatable {
    let label: String
    let attachment: Attachment?
    let source: VisualSource?

    var media: PresentMedia? {
        guard case let .present(media) = attachment?.availability else { return nil }
        return media
    }
}

@MainActor @Observable
final class VisualReview {
    var annotations: VisualAnnotationStore
    let attachments: AttachmentStore
    let cache: VerifiedImageCache<VerifiedImage>
    var zoom = 1.0
    var pan = ViewportPoint.zero
    var actualPixels = false
    var annotating = false
    var baseline = false
    var peeking = false
    var frameIndex = 0
    var pairKey: Data?
    var verified = false

    init(annotations: VisualAnnotationStore, attachments: AttachmentStore) {
        self.annotations = annotations
        self.attachments = attachments
        cache = VerifiedImageCache { media in
            try await VerifiedImage.load(media, from: attachments)
        }
    }

    var choices: [Choice] {
        annotations.spec.choices
    }

    func choice(for source: VisualSource) -> Choice? {
        annotations.spec.candidate(source.candidateId)
    }

    var pair: ComparisonPair? {
        let pairs = annotations.manifest?.visiblePairs ?? []
        return pairs.first { Data($0.id.utf8) == pairKey } ?? pairs.first
    }

    var frames: [VisualFrame] {
        pairFrames + candidateFrames
    }

    private var pairFrames: [VisualFrame] {
        guard let pair else { return [] }
        return [pairFrame("Before", id: pair.beforeAttachmentId),
                pairFrame("After", id: pair.afterAttachmentId)]
    }

    private func pairFrame(_ label: String, id: AttachmentId?) -> VisualFrame {
        let choice = id.flatMap { key in choices.first { $0.attachmentIds.contains(key) } }
        return frame(label, id: id, choice: choice)
    }

    private var candidateFrames: [VisualFrame] {
        let paired = Set((annotations.spec.comparisonManifest?.pairs ?? []).flatMap {
            [$0.beforeAttachmentId, $0.afterAttachmentId].compactMap(\.self)
        })
        return choices.flatMap { choice in
            let ids = choice.attachmentIds.filter { !paired.contains($0) }
            return ids.map { id in
                let suffix = ids.count == 1 ? "" : " · \(id.stringValue)"
                return frame(choice.label + suffix, id: id, choice: choice)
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

    var needsCoverage: Bool {
        annotations.manifest != nil && !verified
    }

    func frame(_ label: String, id: AttachmentId?, choice: Choice? = nil) -> VisualFrame {
        let attachment = annotations.evidence.attachments.first { $0.id == id }
        let source = id.flatMap { key in
            choice.flatMap { annotations.source(candidateId: $0.id, attachmentId: key) }
        }
        return VisualFrame(label: label, attachment: attachment, source: source)
    }

    func inspect(_ index: Int) {
        guard frames.indices.contains(index) else { return }
        if let id = frames[index].source?.candidateId {
            annotations.inspect(id)
        }
        baseline = false
        frameIndex = index
    }

    func reset() {
        zoom = 1
        pan = .zero
        actualPixels = false
    }

    func zoomOut() {
        zoom = max(1, zoom / 2)
        if zoom == 1, !actualPixels {
            pan = .zero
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

    private func load(_ frame: VisualFrame) async {
        guard let id = frame.attachment?.id, let media = frame.media else { return }
        await cache.load(id, media: media)
        annotations.manifest?.setUnavailable(cache.unverified)
    }

    func prepare(_ visible: [VisualFrame]) async {
        cache.retain(only: Set(visible.compactMap { $0.attachment?.id }))
        for frame in visible {
            guard !Task.isCancelled else { return }
            await load(frame)
        }
    }

    func verify() async {
        let inputs = annotations.manifest?.pairs.flatMap { pair in
            [frame("Before", id: pair.beforeAttachmentId),
             frame("After", id: pair.afterAttachmentId)]
        } ?? []
        for input in inputs {
            guard !Task.isCancelled else { return }
            await load(input)
        }
        if !Task.isCancelled {
            verified = true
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
    let onSend: (ChoiceAnswer) -> Void
    let onAskBack: () -> Void

    var body: some View {
        if let annotations = VisualAnnotationStore(request: request) {
            ReviewBody(request: request, annotations: annotations, attachments: attachments,
                       onSend: onSend, onAskBack: onAskBack)
                .id(DraftOwner(accountId: request.authority.recipientId,
                               requestId: request.identity.requestId,
                               attachments: ObjectIdentifier(attachments)))
        }
    }
}

private struct DraftOwner: Hashable {
    let accountId: AccountId
    let requestId: RequestId
    let attachments: ObjectIdentifier
}

private struct ReviewBody: View {
    let request: DecisionRequest
    let onSend: (ChoiceAnswer) -> Void
    let onAskBack: () -> Void
    @State private var review: VisualReview

    init(
        request: DecisionRequest, annotations: VisualAnnotationStore,
        attachments: AttachmentStore, onSend: @escaping (ChoiceAnswer) -> Void,
        onAskBack: @escaping () -> Void
    ) {
        self.request = request
        self.onSend = onSend
        self.onAskBack = onAskBack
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
            ReviewFooter(review: review, onSend: onSend)
        }
        .id(ObjectIdentifier(review))
        .disabled(!review.annotations.reviews(request))
        .task(id: request) {
            if !review.annotations.reviews(request) {
                var annotations = review.annotations
                annotations.revise(request)
                review = VisualReview(annotations: annotations, attachments: review.attachments)
            }
            await review.verify()
        }
    }

    private var extraChoices: [Choice] {
        let framed = review.frames.compactMap(\.source?.candidateId)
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
