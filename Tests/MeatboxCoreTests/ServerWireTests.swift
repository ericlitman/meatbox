import Foundation
@testable import MeatboxCore
import Testing

private struct ServerWire: Decodable {
    let initialSnapshot: SyncSnapshot
    let snapshot: SyncSnapshot
    let page: SyncPage
    let draft: RemoteDraft
    let draftConflict: DraftConflict
    let draftDeleteConflict: DraftConflict
    let answerReceipt: SubmissionReceipt
    let askReceipt: SubmissionReceipt
    let revisionUpdate: RevisionUpdate
    let cancellation: CancellationRequest
    let acknowledgement: EventAcknowledgement
}

private let wireFixture = contractRoot.appending(path: "fixtures/synthetic/wire/v1/sync.json")

@Test func rustServerWireDecodesAndSyncs() throws {
    let wire = try JSONDecoder().decode(ServerWire.self, from: Data(contentsOf: wireFixture))
    let account = wire.draft.draft.accountId

    var incremental = InboxCache()
    try incremental.reset(wire.initialSnapshot, account: account)
    let drafts = try incremental.apply(wire.page, config: nil, account: account)
    var restored = InboxCache()
    try restored.reset(wire.snapshot, account: account)
    #expect(incremental.cursor == wire.snapshot.cursor)
    #expect(incremental.requests == restored.requests)
    #expect(incremental.deliveries == restored.deliveries)
    #expect(restored.requests.count == 2)
    #expect(drafts.last == wire.snapshot.drafts.first)

    #expect(wire.snapshot.drafts.first?.conflictBranches.count == 1)
    let cleared = try #require(drafts.last)
    #expect(cleared.draft.items.isEmpty && cleared.draft.generalNote == nil)
    #expect(cleared.draftVersion == wire.draft.draftVersion + 1)
    var device = LocalDraftRecord(draft: wire.draft.draft, draftVersion: wire.draft.draftVersion,
                                  unsynced: false, observedRemoteVersion: wire.draft.draftVersion)
    device.reconcile(cleared, sent: nil)
    #expect(device.draft == cleared.draft)
    #expect(device.draftVersion == cleared.draftVersion)
    #expect(wire.draftConflict.currentDraft == wire.draft.draft)
    #expect(wire.draftConflict.currentVersion == wire.draft.draftVersion)
    #expect(wire.draftDeleteConflict.savedConflictBranchId == nil)
    #expect(wire.draftDeleteConflict.currentDraft == wire.draft.draft)
    guard case .clarificationQuestion = wire.askReceipt.event.payload else {
        Issue.record("ask receipt carries \(wire.askReceipt.event.payload)")
        return
    }
    #expect(wire.askReceipt.currentRevision == 1)
    #expect(wire.answerReceipt.event.eventId == wire.acknowledgement.eventId)
    #expect(wire.revisionUpdate.replacement.revision.revision == 2)
    #expect(wire.cancellation.baseRevision == 2)
}

@Test func primaryDraftDeletionSendsItsExpectedVersion() async throws {
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: wireFixture))
    guard case let .object(fields) = fixture, let conflict = fields["draftDeleteConflict"] else {
        throw ContractError.invalid("draftDeleteConflict")
    }
    let body = try conflict.canonicalJSON()
    let account = "X-Meatbox-Account-Id: synthetic\r\n"
    let deleted = try StubServer(responding: "HTTP/1.1 204 No Content\r\n\(account)\r\n")
    let stale = try StubServer(responding: "HTTP/1.1 409 Conflict\r\n\(account)"
        + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
    let roots = [testDirectory(), testDirectory()]
    defer { roots.forEach { try? FileManager.default.removeItem(at: $0) } }
    let id = try RequestId("req_hREWkDnAoEYl9r8jaPXinQ")

    let primary = try await pairedTransport(deleted.start(), root: roots[0],
                                            credentials: InMemoryCredentialStore())
    try await primary.deleteDraft(id, revision: 1, branchId: "main", expectedVersion: 3)
    let sent = try #require(String(bytes: deleted.received.withLock { $0.first ?? Data() },
                                   encoding: .utf8))
    #expect(sent.hasPrefix("DELETE /v1/requests/\(id.stringValue)/drafts?"))
    #expect(sent.contains("branchId=main&expectedVersion=3 "))

    let outdated = try await pairedTransport(stale.start(), root: roots[1],
                                             credentials: InMemoryCredentialStore())
    do {
        try await outdated.deleteDraft(id, revision: 1, branchId: "main", expectedVersion: 0)
        Issue.record("expected a draft conflict")
    } catch let conflict as DraftConflict {
        #expect(conflict.savedConflictBranchId == nil)
        #expect(conflict.currentVersion == 1)
        #expect(conflict.conflictBranches.count == 1)
    }
}
