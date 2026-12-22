public extension SyncEngine {
    func saveSummary(
        _ entry: CachedSummary,
        for id: RequestId,
        matching: @Sendable (PendingDecisionSummary, DecisionRequest) -> Bool
    ) -> Bool {
        let account = drafts.account
        return (try? account.coordinated {
            guard let cache = try diskCache(),
                  let row = InboxOrdering.project(cache, freshness: freshness)[.toAnswer]
                  .first(where: { $0.id == id }),
                  let request = cache.requests[id],
                  request.identity == row.identity,
                  request.authority.recipientId == account.accountId,
                  request.revision.state != .staged,
                  request.revision.revision == row.expectedRevision,
                  matching(row, request)
            else { return false }
            try account.saveSummaryUnlocked(entry, for: id)
            return true
        }) ?? false
    }
}
