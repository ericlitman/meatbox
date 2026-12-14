import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private struct CompetingDraft: DraftTransport {
    let other: String

    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) throws -> RemoteDraft {
        var current = draft
        current.generalNote = other
        throw DraftConflict(currentVersion: expectedVersion + 1, currentDraft: current,
                            savedConflictBranchId: "local", conflictBranches: [])
    }
}

@Test func draftConflictPreservation() async throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let notes = Gen.string(charset: .unicode)
    try await checkPropertyAsync(notes, seed: 12, maxRuns: 24) { context, note in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let store = DraftFileStore(account: account)
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = note
        draft.selectedChoiceId = "fast"
        draft.askBackDraft = "ask"
        var viewport = DraftViewport()
        viewport.viewedItemId = "review"
        try store.edit(draft, viewport: viewport)
        try store.flushNow()
        let reopened = DraftFileStore(account: account)
        let loaded = try reopened.load(id, revision: 1)
        try context.assert(loaded?.draft == draft && loaded?.viewport == viewport)
        let coordinator = DraftSyncCoordinator(
            store: reopened,
            transport: CompetingDraft(other: "peer")
        )
        try await coordinator.sync(id, revision: 1)
        let recovered = try DraftFileStore(account: account).load(id, revision: 1)
        try context.assert(recovered?.draft.generalNote == "peer" && recovered?.draftVersion == 1)
        try context.assert(recovered?.conflictBranches.map(\.draft) == [draft])
        try context.assert(recovered?.viewport == viewport && recovered?.unsynced == false)
        let next = try reopened.load(id, revision: 2)
        try context.assert(next == nil)
        let encoded = try JSONValue(encoding: draft)
        try context.assert(encoded["viewedItemId"] == nil && encoded["viewport"] == nil)
    }
}

@Test func accountIsolation() async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    try await checkPropertyAsync(Gen.int(in: 0 ... 9999), seed: 13, maxRuns: 24) { context, seed in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let other = try AccountDirectory(root: root, accountId: AccountId("../account/\(seed)"))
        let server = ReplayTransport(snapshot([request]))
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()
        try await InboxActionController(engine: engine).answer(.respond("text"), for: request)
        let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        try engine.drafts.edit(draft)
        try engine.drafts.flushNow()
        let digest = request.revision.contentDigest
        let blob = account.blob(digest)
        try account.write(seed, to: blob)
        try engine.drafts.close()
        let inactive = try? await engine.current()
        let late = try? engine.drafts.load(id, revision: 1)
        try context.assert(inactive == nil && late == nil)
        let mismatched = try? SyncEngine(account: other, transport: server)
        try context.assert(mismatched == nil)
        let foreign = ReplayTransport(snapshot([request]), account: other.accountId)
        let empty = try SyncEngine(account: other, transport: foreign)
        let cache = try await empty.current().0
        let newDraft = try empty.drafts.load(id, revision: 1)
        try context.assert(cache.requests.isEmpty && cache.journal.isEmpty && newDraft == nil)
        try context.assert(!FileManager.default.fileExists(atPath: other.blob(digest).path))
        do {
            try await empty.synchronize()
            throw ContractError.invalid("expected rejection")
        } catch InboxError.wrongAccount {}
    }
}
