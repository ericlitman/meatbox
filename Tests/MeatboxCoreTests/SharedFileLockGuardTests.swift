import Darwin
import Foundation
@testable import MeatboxCore
import os
import Testing

struct SharedFileLockGuardTests {
    @Test func refusingGuardSkipsFilesystemAndClosure() throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "locks")
        let lockFile = folder.appending(path: "refused.lock")
        let gate = BackgroundLockGate { _ in nil }
        var ran = false
        SharedFileLock.$scopedGate.withValue(gate) {
            #expect(throws: SharedFileLockError.backgroundSuspended) {
                try SharedFileLock.withLock(at: lockFile) {
                    ran = true
                }
            }
        }
        #expect(!ran)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(!FileManager.default.fileExists(atPath: lockFile.path))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        flock(descriptor, LOCK_UN)
    }

    @Test func expirationDrainsActiveSectionAbortsWaitersAndRearms() throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let activeLock = root.appending(path: "locks/active.lock")
        let contendedLock = root.appending(path: "locks/contended.lock")
        let externalDescriptor = try holdExternalLock(at: contendedLock)
        defer {
            flock(externalDescriptor, LOCK_UN)
            close(externalDescriptor)
        }

        let endedAssertions = OSAllocatedUnfairLock(initialState: 0)
        let gate = BackgroundLockGate { _ in
            { endedAssertions.withLock { $0 += 1 } }
        }
        let active = startHeldLock(at: activeLock, gate: gate)
        let waiter = startWaitingLock(at: contendedLock, gate: gate)

        let drainDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            gate.expireAndDrain()
            drainDone.signal()
        }
        #expect(waiter.done.wait(timeout: .now() + 2) == .success)
        #expect(!waiter.ran.withLock { $0 })
        #expect(waiter.error.withLock { $0 } == .backgroundSuspended)
        #expect(drainDone.wait(timeout: .now() + 0.05) == .timedOut)

        SharedFileLock.$scopedGate.withValue(gate) {
            #expect(throws: SharedFileLockError.backgroundSuspended) {
                try SharedFileLock.withLock(at: root.appending(path: "locks/new.lock")) {}
            }
        }
        let endedBeforeRelease = endedAssertions.withLock { $0 }
        active.release.signal()
        #expect(drainDone.wait(timeout: .now() + 2) == .success)
        #expect(active.done.wait(timeout: .now() + 2) == .success)
        #expect(endedAssertions.withLock { $0 } > endedBeforeRelease)
        try expectLockAvailable(at: activeLock)
        try expectRearmReopens(lock: activeLock, gate: gate)
    }

    @Test func nestedCommitGuardUnwindsWithoutDeadlockOnExpiration() throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try AppGroupStorage.resolve(
            declaredGroup: nil, containerURL: { _ in nil },
            legacyRoot: root, allowMigration: true
        )
        let owner = try AccountId("owner")
        try storage.saveAccounts([
            ServerAccount(id: owner, name: "Owner", endpoint: URL(filePath: "/"), key: ""),
        ])

        let gate = BackgroundLockGate { _ in {} }
        let enteredOuter = DispatchSemaphore(value: 0)
        let expirationStarted = DispatchSemaphore(value: 0)
        let account = AccountDirectory(root: storage.root, accountId: owner) {
            enteredOuter.signal()
            expirationStarted.wait()
            return try storage.loadAccounts().first?.id == owner
        }

        let wrote = OSAllocatedUnfairLock(initialState: false)
        let nestedError = OSAllocatedUnfairLock<SharedFileLockError?>(initialState: nil)
        let outerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            SharedFileLock.$scopedGate.withValue(gate) {
                do {
                    try account.coordinated { wrote.withLock { $0 = true } }
                } catch let error as SharedFileLockError {
                    nestedError.withLock { $0 = error }
                } catch {}
            }
            outerDone.signal()
        }
        #expect(enteredOuter.wait(timeout: .now() + 2) == .success)

        let drainDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            gate.expireAndDrain()
            drainDone.signal()
        }
        while !gate.shouldAbortWaitingLock {
            Thread.sleep(forTimeInterval: 0.002)
        }
        expirationStarted.signal()
        #expect(outerDone.wait(timeout: .now() + 2) == .success)
        #expect(drainDone.wait(timeout: .now() + 2) == .success)
        #expect(!wrote.withLock { $0 })
        #expect(nestedError.withLock { $0 } == .backgroundSuspended)
    }

    @Test(arguments: [false, true])
    func appGroupStorageResolvePropagatesLockRefusal(shared: Bool) throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appending(path: "legacy")
        let container = root.appending(path: "group")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let sentinel = legacy.appending(path: "keep.txt")
        try Data("keep".utf8).write(to: sentinel)

        let allow = OSAllocatedUnfairLock(initialState: false)
        let gate = BackgroundLockGate { _ in
            if allow.withLock({ $0 }) {
                return {}
            }
            return nil
        }

        SharedFileLock.$scopedGate.withValue(gate) {
            #expect(throws: SharedFileLockError.backgroundSuspended) {
                try AppGroupStorage.resolve(
                    declaredGroup: shared ? "group.example" : nil,
                    containerURL: { _ in container },
                    legacyRoot: legacy,
                    allowMigration: true
                )
            }
        }
        #expect(FileManager.default.fileExists(atPath: sentinel.path))
        if shared {
            #expect(!FileManager.default.fileExists(
                atPath: container.appending(path: "Meatbox/locks").path
            ))
        }

        allow.withLock { $0 = true }
        let storage = try SharedFileLock.$scopedGate.withValue(gate) {
            try AppGroupStorage.resolve(
                declaredGroup: shared ? "group.example" : nil,
                containerURL: { _ in container },
                legacyRoot: legacy,
                allowMigration: true
            )
        }
        #expect(storage.isPublished)
    }

    @Test func draftFileStoreCloseDeactivatesUnderRefusingGuard() throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try mixedRequests()[0]
        let id = request.identity.requestId
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let store = DraftFileStore(account: account)
        let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        try store.edit(draft)

        let gate = BackgroundLockGate { _ in {} }
        gate.expireAndDrain()
        SharedFileLock.$scopedGate.withValue(gate) {
            store.close()
        }

        gate.rearm()
        SharedFileLock.$scopedGate.withValue(gate) {
            #expect(throws: CancellationError.self) {
                try store.load(id, revision: 1)
            }
            #expect(throws: CancellationError.self) {
                try store.edit(draft) { $0.generalNote = "late" }
            }
        }
        #expect(store.changes.isEmpty)
    }

    @MainActor @Test func backgroundLockRefusalPreservesDraftsJournalAndSyncFailure() async throws {
        let requests = try mixedRequests()
        let (first, second) = (requests[1], requests[0])
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: first.authority.recipientId)
        let server = DraftServer([first, second])
        let clock = DraftClock()
        let engine = try SyncEngine(
            account: account, transport: server, draftUploadDelay: .seconds(1), sleep: clock.sleep
        )
        let store = InboxStore(engine: engine)
        try await store.refresh()

        try await InboxActionController(engine: engine).answer(.respond("queued"), for: first)
        try await store.reload()
        #expect(store.cache.journal.count == 1)

        let surface = UUID()
        let secondId = second.identity.requestId
        store.editHere(secondId, surface: surface)
        let draft = DraftDocument(request: second, updatedAt: second.revision.updatedAt)
        try store.edit(draft, viewport: DraftViewport(), surface: surface) {
            $0.generalNote = "unsynced note"
        }
        _ = try await clock.timer()

        let gate = BackgroundLockGate { _ in {} }
        gate.expireAndDrain()
        await SharedFileLock.$scopedGate.withValue(gate) {
            await #expect(throws: SharedFileLockError.backgroundSuspended) {
                try await engine.draftSync?.sync(secondId, revision: 1)
            }
            await #expect(throws: SharedFileLockError.backgroundSuspended) {
                try await store.refresh()
            }
        }

        let failedDrafts = await engine.draftSync?.failureSnapshot().failed ?? []
        #expect(failedDrafts.isEmpty)
        #expect(store.failure == nil)
        #expect(try await engine.inboxState().failure == nil)
        #expect(store.cache.journal.count == 1)
        #expect(store.cache.conflicts.isEmpty)
        #expect(try engine.drafts.load(secondId, revision: 1)?.unsynced == true)

        gate.rearm()
        try await SharedFileLock.$scopedGate.withValue(gate) {
            try await store.refresh()
        }
        #expect(store.failure == nil)
        #expect(store.freshness == .live)
        #expect(store.cache.journal.isEmpty)
        #expect(try engine.drafts.load(secondId, revision: 1)?.unsynced == false)
    }
}

private func holdExternalLock(at lockFile: URL) throws -> Int32 {
    try FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    let descriptor = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try #require(descriptor >= 0)
    try #require(flock(descriptor, LOCK_EX) == 0)
    return descriptor
}

private func startHeldLock(
    at lockFile: URL, gate: BackgroundLockGate
) -> (release: DispatchSemaphore, done: DispatchSemaphore) {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        SharedFileLock.$scopedGate.withValue(gate) {
            try? SharedFileLock.withLock(at: lockFile) {
                entered.signal()
                release.wait()
            }
        }
        done.signal()
    }
    #expect(entered.wait(timeout: .now() + 2) == .success)
    return (release, done)
}

private struct WaiterHandle {
    let done: DispatchSemaphore
    let ran: OSAllocatedUnfairLock<Bool>
    let error: OSAllocatedUnfairLock<SharedFileLockError?>
}

private func startWaitingLock(at lockFile: URL, gate: BackgroundLockGate) -> WaiterHandle {
    let started = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    let ran = OSAllocatedUnfairLock(initialState: false)
    let error = OSAllocatedUnfairLock<SharedFileLockError?>(initialState: nil)
    DispatchQueue.global().async {
        SharedFileLock.$scopedGate.withValue(gate) {
            started.signal()
            do {
                try SharedFileLock.withLock(at: lockFile) { ran.withLock { $0 = true } }
            } catch let lockError as SharedFileLockError {
                error.withLock { $0 = lockError }
            } catch {}
        }
        done.signal()
    }
    #expect(started.wait(timeout: .now() + 2) == .success)
    Thread.sleep(forTimeInterval: 0.02)
    return WaiterHandle(done: done, ran: ran, error: error)
}

private func expectLockAvailable(at lockFile: URL) throws {
    let probe = open(lockFile.path, O_RDWR | O_CLOEXEC)
    try #require(probe >= 0)
    defer { close(probe) }
    #expect(flock(probe, LOCK_EX | LOCK_NB) == 0)
    flock(probe, LOCK_UN)
}

private func expectRearmReopens(lock: URL, gate: BackgroundLockGate) throws {
    SharedFileLock.$scopedGate.withValue(gate) {
        #expect(throws: SharedFileLockError.backgroundSuspended) {
            try SharedFileLock.withLock(at: lock) {}
        }
    }
    gate.rearm()
    var ran = false
    try SharedFileLock.$scopedGate.withValue(gate) {
        try SharedFileLock.withLock(at: lock) { ran = true }
    }
    #expect(ran)
}
