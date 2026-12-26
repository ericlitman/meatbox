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

enum AnnotationTool {
    case pin, mark
}

@MainActor @Observable
final class VisualReview {
    var annotations: VisualAnnotationStore
    let attachments: AttachmentStore
    let cache: VerifiedImageCache<VerifiedImage>
    let zoom = ImageZoom()
    var flipInPlace = false
    var sideBySide = false
    var inspecting = false
    var tool: AnnotationTool?
    var acceptsMarks = false
    var outgoing: AskBackComposerModel?
    var versions = ShownVersions()
    private(set) var noteRequests = 0
    var editable = false
    var baseline = false
    var peeking = false
    var frameIndex = 0
    var pairKey: Data?
    var viewedPairKeys: Set<Data> = []
    @ObservationIgnored private var savedPairId: String?
    @ObservationIgnored private var savedItemId: String?

    init(
        annotations: VisualAnnotationStore, attachments: AttachmentStore,
        viewport: DraftViewport = DraftViewport()
    ) {
        self.annotations = annotations
        self.attachments = attachments
        cache = VerifiedImageCache(verifier: { media in
            try await VerifiedImage.verify(media, from: attachments)
        }, loader: { media, limit in
            try await VerifiedImage.load(media, maxPixelSize: limit, from: attachments)
        })
        restore(viewport)
    }

    var annotating: Bool {
        tool != nil
    }

    var choices: [Choice] {
        annotations.spec.orderedChoices
    }

    func choice(for source: VisualSource) -> Choice? {
        annotations.spec.candidate(source.candidateId)
    }

    func show(pair: ComparisonPair?) {
        savedPairId = nil
        savedItemId = nil
        present(pair)
    }

    var frames: [VisualFrame] {
        (pair.map { shownFrames($0) } ?? []) + candidateFrames
    }

    private var manifestFrames: [VisualFrame] {
        annotations.manifest?.pairs.flatMap { pairFrames($0) } ?? []
    }

    var candidateFrames: [VisualFrame] {
        let paired = Set((annotations.spec.comparisonManifest?.pairs ?? []).flatMap {
            [$0.beforeAttachmentId, $0.afterAttachmentId].compactMap(\.self)
        })
        var framed: Set<AttachmentId> = []
        return choices.flatMap { choice in
            let ids = choice.attachmentIds.filter { id in
                !paired.contains(id) && annotations.evidence.attachments.first {
                    $0.id == id
                }?.mediaType.hasPrefix("image/") != false
            }
            return ids.enumerated().compactMap { index, id -> VisualFrame? in
                guard framed.insert(id).inserted else { return nil }
                let owners = choices.filter { $0.attachmentIds.contains(id) }.map(\.displayLabel)
                let suffix = ids.count == 1 ? "" : " · Image \(index + 1)"
                return frame(owners.joined(separator: " / ") + suffix, id: id)
            }
        }
    }

    var flipFrames: [VisualFrame] {
        let frames = frames
        guard let first = frames.first else { return [] }
        return viewedIndex == 0 ? Array(frames.prefix(2)) : [first, frames[viewedIndex]]
    }

    var viewedIndex: Int {
        frames.indices.contains(frameIndex) ? frameIndex : 0
    }

    func chosen(_ frame: VisualFrame) -> Bool {
        frame.sources.contains { annotations.isSelected($0.candidateId) }
    }

    var displayedFrame: VisualFrame? {
        let frames = frames
        let index = displayedIndex
        return frames.indices.contains(index) ? frames[index] : nil
    }

    var displayedIndex: Int {
        if peeking, viewedIndex == 0, frames.count > 1 {
            return 1
        }
        return baseline || peeking ? 0 : viewedIndex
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
        case let .mark(number):
            return displayed.contains { frame in
                marks(on: frame).contains { $0.number == number }
            }
        case nil: return false
        }
    }

    func edit(mark number: UInt32) {
        annotations.beginNoteEdit(for: .mark(number))
        noteRequests += 1
    }

    func inspect(_ index: Int) {
        guard frames.indices.contains(index) else { return }
        savedItemId = nil
        annotations.endNoteEdit()
        if let id = activeSource(frames[index])?.candidateId {
            annotations.inspect(id)
        }
        baseline = false
        frameIndex = index
    }

    func open(_ index: Int) {
        inspect(index)
        inspecting = true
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

    func canSelect(_ choice: Choice) -> Bool {
        annotations.canSelect(choice.id) && !(choice.requiresFullCoverage == true && needsCoverage)
    }

    func answer(replyText: String?, files: [ReplyAttachment]) -> ChoiceAnswer? {
        if let choice = annotations.selectedChoice, !canSelect(choice) {
            return nil
        }
        guard earlierOnScreen == nil else { return nil }
        return annotations.answer(replyText: replyText, attachments: files)
    }

    func image(for frame: VisualFrame) -> VerifiedImage? {
        frame.attachment.flatMap { cache.images[$0.id] }
    }

    func failed(_ frame: VisualFrame) -> Bool {
        frame.attachment.map { cache.failed.contains($0.id) } ?? false
    }

    private func updateAvailability() {
        annotations.manifest?.setUnavailable(cache.unverified)
        let visible = annotations.manifest?.visiblePairs ?? []
        let saved = savedPairId
            .flatMap { id in visible.first { $0.id.utf8.elementsEqual(id.utf8) } }
        let hidden = !visible.contains { Data($0.id.utf8) == pairKey }
        if let saved, Data(saved.id.utf8) != pairKey {
            let item = savedItemId
            present(saved)
            if let index = frames.firstIndex(where: { $0.attachment?.id.stringValue == item }) {
                inspect(index)
            }
        } else if savedPairId == nil, hidden, let first = visible.first {
            present(first)
        }
        if verified {
            savedPairId = nil
            savedItemId = nil
        }
    }

    func prepare(_ displayed: [VisualFrame]) async {
        let visible = retained(displayed)
        cache.retain(only: Set(visible.compactMap { $0.attachment?.id }),
                     fullResolution: fullResolutionId(in: visible))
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
        let sizes = newestFrames.compactMap { frame -> ComparisonAlignmentAnalyzer.Item? in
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

extension VisualReview {
    struct Rasters: Equatable {
        let frames: [VisualFrame]
        let fullResolution: AttachmentId?
    }

    func rasters(_ frames: [VisualFrame]) -> Rasters {
        Rasters(frames: frames, fullResolution: fullResolutionId(in: frames))
    }

    private func fullResolutionId(in visible: [VisualFrame]) -> AttachmentId? {
        guard zoom.actualPixels else { return nil }
        let shown = visible.first { $0 == displayedFrame } ?? visible.first
        return shown?.attachment?.id
    }

    func showsSourcePixels(_ frame: VisualFrame) -> Bool {
        zoom.actualPixels &&
            frame.attachment.map { cache.sourceRasters.contains($0.id) } == true
    }

    func lacksSourcePixels(_ frame: VisualFrame) -> Bool {
        zoom.actualPixels &&
            frame.attachment.map { cache.fullResolutionUnavailable.contains($0.id) } == true
    }

    var viewport: DraftViewport {
        var value = DraftViewport()
        let frames = newestFrames
        let index = versions.all.count > 1 && isPairFlipMode ? 1 : viewedIndex
        let viewed = frames.indices.contains(index) ? frames[index] : nil
        value.viewedItemId = savedItemId ?? viewed?.attachment?.id.stringValue
        value.viewedCandidateId = annotations.viewedCandidateId
        value.zoomScale = zoom.scale
        value.panOffset = zoom.focus
        value.actualPixels = zoom.actualPixels
        value.flipInPlace = flipInPlace
        value.inspecting = inspecting
        value.pairId = savedPairId ?? pair?.id
        value.showingAllPairs = annotations.manifest?.showingAllChoice
        value.viewedPairIds = manifestViewedPairIds
        return value
    }

    private var manifestViewedPairIds: [String]? {
        let ids = annotations.manifest?.pairs.map(\.id)
            .filter { viewedPairKeys.contains(Data($0.utf8)) } ?? []
        return ids.isEmpty ? nil : ids
    }

    private func restore(_ saved: DraftViewport) {
        annotations.manifest?.showingAllChoice = saved.showingAllPairs
        let pairs = annotations.manifest?.visiblePairs ?? []
        let requested = saved.pairId.map { Data($0.utf8) }
        let restored = pairs.first { Data($0.id.utf8) == requested }
        pairKey = (restored ?? pairs.first).map { Data($0.id.utf8) }
        savedPairId = saved.pairId
        viewedPairKeys = Set((saved.viewedPairIds ?? []).map { Data($0.utf8) })
        if let active = pairKey {
            viewedPairKeys.insert(active)
        }
        if let item = saved.viewedItemId, let index = frames.firstIndex(where: {
            $0.attachment?.id.stringValue == item
        }) {
            inspect(index)
        }
        savedItemId = saved.viewedItemId
        if let candidate = saved.viewedCandidateId {
            annotations.inspect(candidate)
        }
        zoom.magnify(to: saved.zoomScale)
        zoom.focus = saved.panOffset ?? .center
        zoom.actualPixels = saved.actualPixels == true
        flipInPlace = saved.flipInPlace ?? isBeforeAfter
        if saved.viewedItemId == nil, isBeforeAfter, frames.indices.contains(1) {
            frameIndex = 1
        }
        inspecting = saved.inspecting == true
    }
}

extension VisualReview {
    var extraChoices: [Choice] {
        let framed = frames.flatMap(\.sources).map(\.candidateId)
        return choices.filter { choice in
            !framed.contains { $0.utf8.elementsEqual(choice.id.utf8) }
        }
    }

    func ordinal(for choice: Choice) -> Int? {
        displayedChoiceIds.prefix(9).firstIndex { $0.sameBytes(choice.id) }.map { $0 + 1 }
    }

    var displayedChoiceIds: [String] {
        if isBeforeAfter {
            return earlierOnScreen == nil ? choices.map(\.id) : []
        }
        var seen: Set<Data> = []
        return (frames.flatMap(\.sources).map(\.candidateId) + extraChoices.map(\.id))
            .filter { seen.insert(Data($0.utf8)).inserted }
    }
}
