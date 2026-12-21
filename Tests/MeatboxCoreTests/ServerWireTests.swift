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

@Test func conversationResponsesRequireThePairedAccount() async throws {
    let id = try RequestId("a/b?#")
    let link = "t3-thread://v2/env/thread"
    for (status, account, expected) in [
        (200, "synthetic", nil as InboxError?),
        (409, "synthetic", InboxError.rejected(409, "t3_project_ambiguous")),
        (503, "synthetic", InboxError.rejected(503, "t3_offline")),
        (200, "other", InboxError.wrongAccount),
        (409, "other", InboxError.wrongAccount),
        (503, "other", InboxError.rejected(503, "http_error")),
    ] {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let code = status == 409 ? "t3_project_ambiguous" : "t3_offline"
        let body = status == 200 ? #"{"threadUrl":"\#(link)"}"# : #"{"code":"\#(code)"}"#
        let server = try StubServer(responding: "HTTP/1.1 \(status) Response\r\n"
            + "X-Meatbox-Account-Id: \(account)\r\nX-Meatbox-Config-Version: 12\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        let client = try await pairedTransport(server.start(), root: root,
                                               credentials: InMemoryCredentialStore())
        do {
            let opened = try await client.ensureConversation(for: id)
            #expect(expected == nil)
            #expect(opened.absoluteString == link)
        } catch let failure as InboxError {
            #expect(failure == expected)
        }
        let version = await client.configVersion
        #expect(version == (account == "synthetic" ? 12 : nil))
        let bytes = server.received.withLock { $0.first ?? Data() }
        let sent = try #require(String(bytes: bytes, encoding: .utf8))
        #expect(sent.hasPrefix("POST /v1/requests/a%2Fb%3F%23/conversation "))
        #expect(sent.contains("Bearer old-token"))
        #expect(sent.hasSuffix("{}"))
    }
}
