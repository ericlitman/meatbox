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
    var zoom = 1.0
    var pan = ViewportPoint.zero
    var actualPixels = false
    var annotating = false
    var baseline = false
    var peeking = false
    var frameIndex = 0
    var pairId: String?
    var verified = false
    private var images: [AttachmentId: VerifiedImage] = [:]
    var dimensions: [AttachmentId: PixelSize] = [:]
    var unavailable: Set<AttachmentId> = [] {
        didSet { annotations.manifest?.setUnavailable(unavailable) }
    }

    init(spec: ChoiceSpec, evidence: Evidence, attachments: AttachmentStore) {
        annotations = VisualAnnotationStore(spec: spec, evidence: evidence)
        self.attachments = attachments
    }

    var choices: [Choice] {
        annotations.spec.choices
    }

    var chosen: Choice? {
        choices.first { $0.id == annotations.selectedChoiceId }
    }

    func choice(for source: VisualSource) -> Choice? {
        choices.first { $0.id == source.candidateId }
    }

    var pair: ComparisonPair? {
        let pairs = annotations.manifest?.visiblePairs ?? []
        return pairs.first { $0.id == pairId } ?? pairs.first
    }

    var frames: [VisualFrame] {
        if annotations.manifest != nil {
            guard let pair else { return [] }
            return [frame("Before", id: pair.beforeAttachmentId),
                    frame("After", id: pair.afterAttachmentId)]
        }
        return choices.flatMap { choice in
            choice.attachmentIds.map { id in
                let suffix = choice.attachmentIds.count == 1 ? "" : " · \(id.stringValue)"
                return frame(choice.label + suffix, id: id, choice: choice)
            }
        }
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

    func canSelect(_ choice: Choice) -> Bool {
        annotations.canSelect(choice.id) && !(choice.requiresFullCoverage == true && needsCoverage)
    }

    var answer: ChoiceAnswer? {
        guard let choice = choices.first(where: { $0.id == annotations.selectedChoiceId }),
              canSelect(choice) else { return nil }
        return annotations.answer()
    }

    func image(for frame: VisualFrame) -> VerifiedImage? {
        frame.attachment.flatMap { images[$0.id] }
    }

    private func load(_ frame: VisualFrame) async {
        guard let id = frame.attachment?.id, let media = frame.media, images[id] == nil
        else { return }
        do {
            let image = try await VerifiedImage.load(media, from: attachments)
            try Task.checkCancellation()
            dimensions[id] = image.orientation.orientedSize(image.sourceSize)
            unavailable.remove(id)
            if frames.contains(frame) {
                images[id] = image
            }
        } catch {
            if !Task.isCancelled {
                unavailable.insert(id)
            }
        }
    }

    func prepareFrames() async {
        let visible = Set(frames.compactMap { $0.attachment?.id })
        images = images.filter { visible.contains($0.key) }
        for frame in frames {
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
            if let id = input.attachment?.id, dimensions[id] == nil {
                await load(input)
            }
        }
        if !Task.isCancelled {
            verified = true
        }
    }

    var alignment: ComparisonAlignmentAnalyzer.Alignment {
        let sizes = frames.compactMap { frame -> ComparisonAlignmentAnalyzer.Item? in
            guard let attachment = frame.attachment else { return nil }
            if let size = dimensions[attachment.id] {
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
        if case let .choice(spec) = request.interaction {
            ReviewBody(spec: spec, evidence: request.evidence, attachments: attachments,
                       onSend: onSend, onAskBack: onAskBack)
                .id(request.identity.requestId)
        }
    }
}

private struct ReviewBody: View {
    let spec: ChoiceSpec
    let evidence: Evidence
    let onSend: (ChoiceAnswer) -> Void
    let onAskBack: () -> Void
    @State private var review: VisualReview

    init(
        spec: ChoiceSpec, evidence: Evidence, attachments: AttachmentStore,
        onSend: @escaping (ChoiceAnswer) -> Void, onAskBack: @escaping () -> Void
    ) {
        self.spec = spec
        self.evidence = evidence
        self.onSend = onSend
        self.onAskBack = onAskBack
        _review = State(initialValue: VisualReview(spec: spec, evidence: evidence,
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
                    .task(id: review.frames) { await review.prepareFrames() }
                ZoomControls(review: review)
            }
            ForEach(extraChoices, id: \.id) { choice in
                ChoiceButton(review: review, choice: choice)
            }
            ReviewFooter(review: review, onSend: onSend)
        }
        .id(ObjectIdentifier(review))
        .disabled(review.annotations.evidence != evidence || review.annotations.spec != spec)
        .task(id: reviewID) {
            if review.annotations.evidence != evidence || review.annotations.spec != spec {
                let revised = VisualReview(spec: spec, evidence: evidence,
                                           attachments: review.attachments)
                revised.annotations = review.annotations
                revised.annotations.revise(spec: spec, evidence: evidence)
                review = revised
            }
            await review.verify()
        }
    }

    private var extraChoices: [Choice] {
        if review.annotations.manifest != nil {
            return review.choices
        }
        return review.choices.filter(\.attachmentIds.isEmpty)
    }

    private struct ReviewID: Equatable {
        let spec: ChoiceSpec
        let evidence: Evidence
    }

    private var reviewID: ReviewID {
        ReviewID(spec: spec, evidence: evidence)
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
