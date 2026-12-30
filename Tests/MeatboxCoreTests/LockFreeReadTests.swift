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

    @Test(arguments: ["stillValid", "removed", "changedRevision", "changedToken"])
    func saveSummaryValidatesOutsideFlockAndRevalidatesOnMutation(scenario: String) async throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let requests = try mixedRequests()
        let (first, second) = (requests[1], requests[0])
        let firstId = first.identity.requestId
        let owner = first.authority.recipientId
        let account = AccountDirectory(root: root, accountId: owner)
        let server = ReplayTransport(snapshot([first, second]), drops: 0, token: "a")
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()

        let inboxFile = account.directory.appending(component: "inbox.json")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let lockFreeDuringMatching = OSAllocatedUnfairLock(initialState: false)
        let summary = CachedSummary(key: Data([1, 2]), text: "Updated summary")

        let saved = await engine.saveSummary(summary, for: firstId) { _, request in
            let count = calls.withLock { current -> Int in
                current += 1
                return current
            }
            if count == 1 {
                lockFreeDuringMatching.withLock { $0 = isFlockFree(at: account.lockFile) }
                mutateInbox(
                    at: inboxFile, account: account, first: first, second: second,
                    scenario: scenario
                )
            }
            return request.revision.revision == 1
        }

        #expect(lockFreeDuringMatching.withLock { $0 })
        if scenario == "stillValid" {
            #expect(saved)
            #expect(calls.withLock { $0 } == 2)
            #expect(account.loadSummaries() == [firstId.stringValue: summary])
        } else {
            #expect(!saved)
            #expect(account.loadSummaries().isEmpty)
        }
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
    DispatchQueue.global().async {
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

private func isFlockFree(at lockFile: URL) -> Bool {
    let descriptor = open(lockFile.path, O_RDWR | O_CLOEXEC)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    let acquired = flock(descriptor, LOCK_EX | LOCK_NB) == 0
    if acquired {
        flock(descriptor, LOCK_UN)
    }
    return acquired
}

private func mutateInbox(
    at inboxFile: URL,
    account: AccountDirectory,
    first: DecisionRequest,
    second: DecisionRequest,
    scenario: String
) {
    guard var disk = try? account.load(InboxCache.self, at: inboxFile) else { return }
    let owner = first.authority.recipientId
    switch scenario {
    case "stillValid":
        try? disk.reset(snapshot([first], cursor: 2), account: owner)
    case "removed":
        try? disk.reset(snapshot([second], cursor: 2), account: owner)
    case "changedRevision":
        let revised = try? altered(first, field: "revision", key: "revision", value: .number(2))
        if let revised {
            try? disk.reset(snapshot([revised, second], cursor: 2), account: owner)
        }
    case "changedToken":
        disk.rescope(to: "other-token")
    default:
        break
    }
    try? account.write(disk, to: inboxFile)
}
