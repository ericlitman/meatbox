import Foundation

public struct ComparisonManifestEngine: Sendable {
    public enum CoverageStatus: Equatable, Sendable {
        case complete
        case incomplete(missingPairIds: [String])
    }

    public let pairs: [ComparisonPair]
    public let declaredItemCount: UInt32?
    public var showingAllChoice: Bool?
    public private(set) var flaggedPairIds: [String] = []
    private let present: Set<AttachmentId>
    private var unavailable: Set<AttachmentId> = []

    public init(manifest: ComparisonManifest, evidence: Evidence) {
        pairs = manifest.pairs
        declaredItemCount = evidence.declaredItemCount
        present = Set(evidence.attachments.compactMap { item in
            guard item.mediaType.hasPrefix("image/"), case .present = item.availability
            else { return nil }
            return item.id
        })
    }

    public var showingAll: Bool {
        get { showingAllChoice ?? !pairs.contains(where: needsAttention) }
        set { showingAllChoice = newValue }
    }

    private func needsAttention(_ pair: ComparisonPair) -> Bool {
        pair.isException || !hasBothImages(pair)
    }

    public var showsExceptionsFilter: Bool {
        let count = pairs.filter(needsAttention).count
        return count > 0 && count < pairs.count
    }

    public var coverageStatus: CoverageStatus {
        let missing = pairs.filter { !hasBothImages($0) }.map(\.id)
        let matches = declaredItemCount.map { Int($0) == pairs.count } ?? true
        guard !pairs.isEmpty, matches, missing.isEmpty else {
            return .incomplete(missingPairIds: missing)
        }
        return .complete
    }

    public var visiblePairs: [ComparisonPair] {
        !showsExceptionsFilter || showingAll ? pairs : pairs.filter(needsAttention)
    }

    public func hasBothImages(_ pair: ComparisonPair) -> Bool {
        guard let before = pair.beforeAttachmentId, let after = pair.afterAttachmentId
        else { return false }
        return present.contains(before) && present.contains(after)
            && !unavailable.contains(before) && !unavailable.contains(after)
    }

    public mutating func setUnavailable(_ ids: Set<AttachmentId>) {
        unavailable = ids
    }

    public func isFlagged(_ id: String) -> Bool {
        flaggedPairIds.contains { $0.utf8.elementsEqual(id.utf8) }
    }

    public mutating func toggleFlag(_ id: String) {
        guard pairs.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) else { return }
        if let index = flaggedPairIds.firstIndex(where: { $0.utf8.elementsEqual(id.utf8) }) {
            flaggedPairIds.remove(at: index)
        } else {
            flaggedPairIds.append(id)
        }
    }
}
