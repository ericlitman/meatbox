import Darwin
import Foundation
@testable import MeatboxCore
import os
import Testing

struct LockFreeReadTests {
    @MainActor @Test func draftFileStoreLoadIsLockFreeAndPreservesInvariants() throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try mixedRequests()[0]
        let id = request.identity.requestId
        let owner = request.authority.recipientId
        let liveGuard = OSAllocatedUnfairLock(initialState: true)
        let account = AccountDirectory(root: root, accountId: owner) {
            liveGuard.withLock { $0 }
        }
        let store = DraftFileStore(account: account)
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = "saved"
        try store.edit(draft)

        try withHeldFlock(at: account.lockFile) {
            let loaded = try store.load(id, revision: 1)
            #expect(loaded?.draft.generalNote == "saved")
        }
        try exerciseConcurrentDraftReads(store: store, baseDraft: draft, id: id)

        liveGuard.withLock { $0 = false }
        #expect(throws: CancellationError.self) { try store.load(id, revision: 1) }
        liveGuard.withLock { $0 = true }
        store.close()
        #expect(throws: CancellationError.self) { try store.load(id, revision: 1) }

        let fresh = AccountDirectory(root: root, accountId: owner)
        let freshStore = DraftFileStore(account: fresh)
        try AccountSessionManager(root: root, credentials: InMemoryCredentialStore()).revoke(owner)
        #expect(throws: CancellationError.self) { try freshStore.load(id, revision: 1) }
    }

    @Test func reloadFromDiskIsLockFreeAndChecksRevocationAndToken() async throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try mixedRequests()[0]
        let owner = request.authority.recipientId
        let liveGuard = OSAllocatedUnfairLock(initialState: true)
        let account = AccountDirectory(root: root, accountId: owner) {
            liveGuard.withLock { $0 }
        }
        let server = ReplayTransport(snapshot([request]), drops: 0, token: "a")
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()

        let descriptor = open(account.lockFile.path, O_RDWR | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)
        try await engine.reloadFromDisk()
        flock(descriptor, LOCK_UN)

        liveGuard.withLock { $0 = false }
        await #expect(throws: CancellationError.self) { try await engine.reloadFromDisk() }
        liveGuard.withLock { $0 = true }

        let inboxFile = account.directory.appending(component: "inbox.json")
        var tampered = try #require(try account.load(InboxCache.self, at: inboxFile))
        tampered.rescope(to: "different-token-hash")
        try account.write(tampered, to: inboxFile)
        await #expect(throws: InboxError.wrongAccount) { try await engine.reloadFromDisk() }

        engine.drafts.close()
        await #expect(throws: CancellationError.self) { try await engine.reloadFromDisk() }
    }
}

private func withHeldFlock(at lockFile: URL, _ body: () throws -> Void) throws {
    let descriptor = open(lockFile.path, O_RDWR | O_CLOEXEC)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    try #require(flock(descriptor, LOCK_EX) == 0)
    defer { flock(descriptor, LOCK_UN) }
    try body()
}

private func exerciseConcurrentDraftReads(
    store: DraftFileStore, baseDraft: DraftDocument, id: RequestId
) throws {
    let stop = OSAllocatedUnfairLock(initialState: false)
    let writerDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        var step = 0
        while !stop.withLock({ $0 }) {
            step += 1
            var updated = baseDraft
            updated.generalNote = "edit-\(step)"
            _ = try? store.edit(updated)
        }
        writerDone.signal()
    }
    for _ in 0 ..< 40 {
        let record = try store.load(id, revision: 1)
        let note = try #require(record?.draft.generalNote)
        #expect(note == "saved" || note.hasPrefix("edit-"))
    }
    stop.withLock { $0 = true }
    #expect(writerDone.wait(timeout: .now() + 2) == .success)
}
