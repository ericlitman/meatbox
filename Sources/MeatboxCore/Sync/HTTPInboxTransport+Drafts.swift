import Foundation

public extension HTTPInboxTransport {
    func draft(_ id: RequestId, revision: UInt32) async throws -> RemoteDraft {
        try await read(resource(id, "drafts", query: [
            URLQueryItem(name: "baseRevision", value: String(revision)),
        ]))
    }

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

    func deleteDraft(
        _ id: RequestId,
        revision: UInt32,
        branchId: String,
        expectedVersion: UInt64? = nil
    ) async throws {
        let call = try await resource(id, "drafts", method: "DELETE", query: [
            URLQueryItem(name: "baseRevision", value: String(revision)),
            URLQueryItem(name: "branchId", value: branchId),
        ] + (expectedVersion.map {
            [URLQueryItem(name: "expectedVersion", value: String($0))]
        } ?? []))
        _ = try await send(call, accepting: [200, 204])
    }
}
