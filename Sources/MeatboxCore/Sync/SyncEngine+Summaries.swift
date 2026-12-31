import Foundation

extension SyncEngine {
    func readInboxData() throws -> Data? {
        do {
            return try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func decodeDiskCache(from data: Data) throws -> InboxCache {
        let saved = try JSONDecoder().decode(InboxCache.self, from: data)
        guard saved.requests.values.allSatisfy({ $0.authority.recipientId == account.accountId }),
              saved.tokenHash == cache.tokenHash,
              transport.tokenHash == nil || transport.tokenHash == saved.tokenHash
        else { throw InboxError.wrongAccount }
        return saved
    }

    func diskCache() throws -> InboxCache? {
        guard let data = try readInboxData() else { return nil }
        return try decodeDiskCache(from: data)
    }
}

public extension SyncEngine {
    func saveSummary(
        _ entry: CachedSummary,
        for id: RequestId,
        matching: @Sendable (PendingDecisionSummary, DecisionRequest) -> Bool
    ) -> Bool {
        let account = drafts.account
        var candidate: Data?
        do {
            while true {
                let raw: Data? = if let pending = candidate {
                    pending
                } else {
                    try account.readUnlocked { try readInboxData() }
                }
                candidate = nil
                guard let raw else { return false }
                let validated = try account.readUnlocked {
                    try matchesSummaryTarget(in: raw, id: id, matching: matching)
                }
                guard validated else { return false }
                enum Commit {
                    case saved
                    case missing
                    case changed(Data)
                }
                let result: Commit = try account.coordinated {
                    guard let current = try readInboxData() else { return .missing }
                    guard current == raw else { return .changed(current) }
                    try account.saveSummaryUnlocked(entry, for: id)
                    return .saved
                }
                switch result {
                case .saved: return true
                case .missing: return false
                case let .changed(updated): candidate = updated
                }
            }
        } catch {
            return false
        }
    }

    private func matchesSummaryTarget(
        in data: Data,
        id: RequestId,
        matching: @Sendable (PendingDecisionSummary, DecisionRequest) -> Bool
    ) throws -> Bool {
        let saved = try decodeDiskCache(from: data)
        guard let row = InboxOrdering.project(saved, freshness: freshness)[.toAnswer]
            .first(where: { $0.id == id }),
            let request = saved.requests[id],
            request.identity == row.identity,
            request.authority.recipientId == drafts.account.accountId,
            request.revision.state != .staged,
            request.revision.revision == row.expectedRevision,
            matching(row, request)
        else { return false }
        return true
    }
}
