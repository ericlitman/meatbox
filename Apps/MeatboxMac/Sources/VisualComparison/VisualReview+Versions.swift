import MeatboxCore

struct ShownVersions {
    private(set) var all: [ComparisonVersion] = []
    private(set) var earlier: ComparisonVersion?
    private(set) var lastEarlier: ComparisonVersion?

    var shown: ComparisonVersion? {
        earlier ?? all.last
    }

    var newestLabel: String {
        all.count > 1 ? all.last?.label ?? "After" : "After"
    }

    mutating func load(_ loaded: [ComparisonVersion]) {
        func reloaded(_ version: ComparisonVersion?) -> ComparisonVersion? {
            loaded.dropLast().first { $0.revision == version?.revision }
        }
        all = loaded
        earlier = reloaded(earlier)
        lastEarlier = reloaded(lastEarlier)
    }

    mutating func select(_ version: ComparisonVersion) {
        earlier = version == all.last ? nil : version
        lastEarlier = earlier ?? lastEarlier
    }

    mutating func selectNewest() {
        earlier = nil
    }
}

extension VisualReview {
    var earlierOnScreen: ComparisonVersion? {
        frameIndex == 0 && !sideBySide ? nil : versions.earlier
    }

    func show(_ version: ComparisonVersion) {
        versions.select(version)
        showSide(1)
    }

    var newestFrames: [VisualFrame] {
        (pair.map { pairFrames($0) } ?? []) + candidateFrames
    }

    func shownFrames(_ pair: ComparisonPair) -> [VisualFrame] {
        var frames = pairFrames(pair)
        if let earlier = versions.earlier {
            frames[1] = frame(of: earlier, pair)
        }
        return frames
    }

    func retained(_ displayed: [VisualFrame]) -> [VisualFrame] {
        guard let last = versions.lastEarlier, let pair else { return displayed }
        let switchable = [pairFrames(pair)[1], frame(of: last, pair)]
        return displayed + switchable.filter { !displayed.contains($0) }
    }

    func sentMarks(on frame: VisualFrame) -> [ImageMark] {
        guard let digest = frame.media?.digest else { return [] }
        return versions.shown?.marks.filter { $0.attachmentDigest == digest } ?? []
    }

    private func frame(of version: ComparisonVersion, _ pair: ComparisonPair) -> VisualFrame {
        VisualFrame(label: version.label, attachment: version.after(for: pair), sources: [])
    }
}
