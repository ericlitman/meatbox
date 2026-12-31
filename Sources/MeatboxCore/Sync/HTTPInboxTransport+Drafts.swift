import Foundation

public extension HTTPInboxTransport {
    func putDraft(
        _ draft: DraftDocument,
        expectedVersion: UInt64
    ) async throws -> RemoteDraft {
        guard draft.accountId == account?.accountId else { throw InboxError.wrongAccount }
        struct Update: Encodable {
            let baseRevision: UInt32
            let expectedVersion: UInt64
            let draft: DraftDocument
        }
        let update = Update(baseRevision: draft.baseRevision, expectedVersion: expectedVersion,
                            draft: draft.synced)
        return try await read(resource(draft.requestId, "drafts", method: "PUT",
                                       body: JSONEncoder().encode(update)))
    }

    func getDraft(_ id: RequestId, baseRevision: UInt32) async throws -> RemoteDraft? {
        let query = [URLQueryItem(name: "baseRevision", value: String(baseRevision))]
        do {
            return try await read(resource(id, "drafts", query: query))
        } catch InboxError.rejected(404, _) {
            return nil
        }
    }
}
