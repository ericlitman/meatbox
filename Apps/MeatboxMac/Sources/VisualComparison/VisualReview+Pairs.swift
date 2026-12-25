import MeatboxCore
import SwiftUI

extension VisualReview {
    var pair: ComparisonPair? {
        annotations.manifest?.pairs.first { Data($0.id.utf8) == pairKey }
    }

    var isBeforeAfter: Bool {
        annotations.manifest != nil
    }

    var isPairFlipMode: Bool {
        isBeforeAfter && frames.count == 2
    }

    var pairPosition: (index: Int, total: Int)? {
        guard let pair, let index = pairOptions.firstIndex(of: pair) else { return nil }
        return (index + 1, pairOptions.count)
    }

    var pairOptions: [ComparisonPair] {
        guard let manifest = annotations.manifest else { return [] }
        let visible = Set(manifest.visiblePairs.map { Data($0.id.utf8) })
        return manifest.pairs.filter { pair in
            let key = Data(pair.id.utf8)
            return key == pairKey || visible.contains(key)
        }
    }

    func pairFrames(_ pair: ComparisonPair) -> [VisualFrame] {
        [frame("Before", id: pair.beforeAttachmentId),
         frame(versions.newestLabel, id: pair.afterAttachmentId)]
    }

    func present(_ pair: ComparisonPair?) {
        annotations.endNoteEdit()
        let side = frames.indices.contains(frameIndex) ? frameIndex : (isBeforeAfter ? 1 : 0)
        pairKey = pair.map { Data($0.id.utf8) }
        frameIndex = min(side, max(0, frames.count - 1))
        baseline = false
        peeking = false
        if let pair {
            viewedPairKeys.insert(Data(pair.id.utf8))
        }
    }

    var offersPins: Bool {
        editable && newestFrames.contains { !$0.sources.isEmpty }
    }

    var offersMarks: Bool {
        acceptsMarks && editable && newestFrames.contains(where: takesMarks)
    }

    var canMark: Bool {
        offersMarks && earlierOnScreen == nil
    }

    func takesMarks(_ frame: VisualFrame) -> Bool {
        frame.attachment.flatMap { annotations.markTarget(for: $0.id) } != nil
    }

    func marks(on frame: VisualFrame) -> [ImageMark] {
        guard earlierOnScreen == nil, let id = frame.attachment?.id, let media = frame.media
        else { return [] }
        return annotations.marks(for: id, digest: media.digest)
    }

    func place(for mark: ImageMark) -> String {
        guard let pair = annotations.manifest?.pairs.first(where: { $0.shows(mark.attachmentId) })
        else { return "" }
        let side = pair.beforeAttachmentId == mark.attachmentId ? "Before" : "After"
        return pairOptions.count > 1 ? "\(pair.name), \(side)" : side
    }

    func focus(mark: ImageMark) {
        guard let owner = annotations.manifest?.pairs.first(where: { $0.shows(mark.attachmentId) })
        else { return }
        versions.selectNewest()
        if annotations.manifest?.visiblePairs.contains(owner) == false {
            annotations.manifest?.showingAll = true
        }
        if pair != owner {
            show(pair: owner)
        }
        if let index = frames.firstIndex(where: { $0.attachment?.id == mark.attachmentId }) {
            inspect(index)
        }
        edit(mark: mark.number)
    }

    func flipPairSide() {
        guard isPairFlipMode else { return }
        showSide(frameIndex == 0 ? 1 : 0)
    }

    func showSide(_ index: Int) {
        guard isPairFlipMode, frames.indices.contains(index) else { return }
        inspect(index)
        if earlierOnScreen != nil {
            tool = nil
        }
        if let position = pairPosition {
            let name = pair?.name ?? "Pair"
            let place = "\(position.index) of \(position.total)"
            AccessibilityNotification.Announcement("\(name), \(frames[index].label), \(place)")
                .post()
        }
    }

    func stepPair(_ delta: Int) {
        guard let position = pairPosition, delta != 0 else { return }
        let index = min(max(0, position.index - 1 + delta), pairOptions.count - 1)
        guard index != position.index - 1 else { return }
        show(pair: pairOptions[index])
    }

    func canStepPair(_ delta: Int) -> Bool {
        guard let position = pairPosition, delta != 0 else { return false }
        return (0 ..< pairOptions.count).contains(position.index - 1 + delta)
    }

    func isPairViewed(_ pair: ComparisonPair) -> Bool {
        viewedPairKeys.contains(Data(pair.id.utf8))
    }

    var pairAspectRatio: Double {
        let sizes = sourceSizes((pair.map { pairFrames($0) } ?? []).reversed())
        guard let size = sizes.first(where: { $0.height > 0 }) else { return 1.6 }
        return size.width / size.height
    }

    var maxInspectorSourceSize: PixelSize? {
        let sizes = sourceSizes(annotations.manifest?.pairs.flatMap { pairFrames($0) } ?? frames)
        guard let width = sizes.map(\.width).max(), let height = sizes.map(\.height).max() else {
            return nil
        }
        return PixelSize(width: width, height: height)
    }

    private func sourceSizes(_ frames: [VisualFrame]) -> [PixelSize] {
        frames.compactMap(\.attachment).compactMap { attachment in
            if let size = cache.dimensions[attachment.id] {
                return size
            }
            guard let width = attachment.widthPx, let height = attachment.heightPx else {
                return nil
            }
            return PixelSize(width: Double(width), height: Double(height))
        }
    }
}
