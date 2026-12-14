import Foundation
@testable import MeatboxCore
import Testing

private struct ServerWire: Decodable {
    let initialSnapshot: SyncSnapshot
    let snapshot: SyncSnapshot
    let page: SyncPage
    let draft: RemoteDraft
    let draftConflict: DraftConflict
    let answerReceipt: SubmissionReceipt
    let askReceipt: SubmissionReceipt
    let revisionUpdate: RevisionUpdate
    let cancellation: CancellationRequest
    let acknowledgement: EventAcknowledgement
}

@Test func rustServerWireDecodesAndSyncs() throws {
    let url = contractRoot.appending(path: "fixtures/synthetic/wire/v1/sync.json")
    let wire = try JSONDecoder().decode(ServerWire.self, from: Data(contentsOf: url))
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
    guard case .clarificationQuestion = wire.askReceipt.event.payload else {
        Issue.record("ask receipt carries \(wire.askReceipt.event.payload)")
        return
    }
    #expect(wire.askReceipt.currentRevision == 1)
    #expect(wire.answerReceipt.event.eventId == wire.acknowledgement.eventId)
    #expect(wire.revisionUpdate.replacement.revision.revision == 2)
    #expect(wire.cancellation.baseRevision == 2)
}
