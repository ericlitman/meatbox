public extension SyncEngine {
    func saveSummary(
        _ entry: CachedSummary,
        for id: RequestId,
        matching: @Sendable (PendingDecisionSummary, DecisionRequest) -> Bool
    ) -> Bool {
        let account = drafts.account
        guard let (cache, freshness) = try? current(),
              let row = InboxOrdering.project(cache, freshness: freshness)[.toAnswer]
              .first(where: { $0.id == id }),
              let request = cache.requests[id],
              request.identity == row.identity,
              request.authority.recipientId == account.accountId,
              request.revision.state != .staged,
              request.revision.revision == row.expectedRevision,
              matching(row, request)
        else { return false }
        account.saveSummary(entry, for: id)
        return true
    }
}
