import Foundation

public protocol DraftTransport: Sendable {
    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) async throws -> RemoteDraft
}

struct DraftSyncUpdate: Sendable {
    let seq: UInt64
    let key: DraftKey
    let failed: Bool
    let synced: Bool
}

public actor DraftSyncCoordinator {
    private struct PendingTimer {
        let token: UInt64
        let task: Task<Void, Never>
    }

    private let store: DraftFileStore
    private let transport: any DraftTransport
    private let delay: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var timers: [DraftKey: PendingTimer] = [:]
    private var sending: [DraftKey: Task<Void, Error>] = [:]
    private var failed: Set<DraftKey> = []
    private var latestEditSeq: [DraftKey: UInt64] = [:]
    private var flushedUpTo: [DraftKey: UInt64] = [:]
    private var eventSeq: UInt64 = 0
    private var closed = false
    private var onUpdate: (@Sendable (DraftSyncUpdate) -> Void)?

    public init(store: DraftFileStore, transport: any DraftTransport) {
        self.init(store: store, transport: transport, delay: .seconds(1))
    }

    init(
        store: DraftFileStore, transport: any DraftTransport, delay: Duration = .seconds(1),
        sleep: @escaping @Sendable (Duration) async throws
            -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.transport = transport
        self.delay = delay
        self.sleep = sleep
        store.observe(self)
    }

    func setUpdateHandler(_ handler: (@Sendable (DraftSyncUpdate) -> Void)?) {
        if !closed {
            onUpdate = handler
        }
    }

    func failureSnapshot() -> (seq: UInt64, failed: Set<DraftKey>) {
        (eventSeq, failed)
    }

    func cancelAll() {
        closed = true
        for timer in timers.values {
            timer.task.cancel()
        }
        timers.removeAll()
        onUpdate = nil
    }

    func schedule(_ key: DraftKey, editSeq: UInt64) {
        guard !closed, editSeq > max(latestEditSeq[key] ?? 0, flushedUpTo[key] ?? 0) else { return }
        latestEditSeq[key] = editSeq
        timers[key]?.task.cancel()
        let task = Task { [weak self, sleep, delay] in
            do {
                try await sleep(delay)
                await self?.runScheduled(key, token: editSeq)
            } catch {}
        }
        timers[key] = PendingTimer(token: editSeq, task: task)
    }

    private func runScheduled(_ key: DraftKey, token: UInt64) async {
        guard !closed, timers[key]?.token == token else { return }
        timers[key] = nil
        while let active = sending[key] {
            _ = try? await active.value
        }
        guard !closed, !Task.isCancelled, timers[key] == nil,
              latestEditSeq[key] == token, token > (flushedUpTo[key] ?? 0) else { return }
        try? await executeUpload(key, drain: false)
    }

    private func pending(_ key: DraftKey) -> Bool {
        timers[key] != nil || (store.changes[key] ?? 0) >
            max(latestEditSeq[key] ?? 0, flushedUpTo[key] ?? 0)
    }

    func syncIfSettled(_ id: RequestId, revision: UInt32) async throws {
        let key = DraftKey(requestId: id, revision: revision)
        guard !pending(key) else { return }
        while let active = sending[key] {
            try await active.value
            guard !pending(key) else { return }
        }
        try await executeUpload(key, drain: false)
    }

    func flushPending(_ id: RequestId, revision: UInt32) async {
        guard pending(DraftKey(requestId: id, revision: revision)) else { return }
        try? await sync(id, revision: revision)
    }

    func flushAllPending() async {
        for key in store.changes.keys {
            guard !Task.isCancelled else { return }
            await flushPending(key.requestId, revision: key.revision)
        }
    }

    private func cancelTimer(_ key: DraftKey) {
        flushedUpTo[key] = store.changes[key]
        timers.removeValue(forKey: key)?.task.cancel()
    }

    public func sync(_ id: RequestId, revision: UInt32) async throws {
        let key = DraftKey(requestId: id, revision: revision)
        cancelTimer(key)
        while let active = sending[key] {
            try await active.value
        }
        guard !closed else { throw CancellationError() }
        try await executeUpload(key, drain: true)
    }

    private func executeUpload(_ key: DraftKey, drain: Bool) async throws {
        let task = Task {
            defer { sending[key] = nil }
            var uploaded = false
            do {
                try await upload(key, drain: drain, uploaded: &uploaded)
            } catch {
                let cancelled = Task.isCancelled && (error as? URLError)?.code == .cancelled
                if !(error is CancellationError), !(error is SharedFileLockError), !cancelled {
                    failed.insert(key)
                    publish(key, synced: uploaded)
                }
                throw error
            }
            if uploaded {
                publish(key, synced: true)
            }
        }
        sending[key] = task
        try await task.value
    }

    private func publish(_ key: DraftKey, synced: Bool) {
        eventSeq += 1
        onUpdate?(DraftSyncUpdate(
            seq: eventSeq,
            key: key,
            failed: failed.contains(key),
            synced: synced
        ))
    }

    private func upload(_ key: DraftKey, drain: Bool, uploaded: inout Bool) async throws {
        var previous: DraftDocument?
        let startingSeq = latestEditSeq[key]
        while !closed {
            if drain {
                cancelTimer(key)
            } else if pending(key) || startingSeq != latestEditSeq[key] {
                return
            }
            guard let record = try store.load(key.requestId, revision: key.revision),
                  record.unsynced
            else {
                if failed.remove(key) != nil {
                    uploaded = true
                }
                return
            }
            guard record.draft != previous else { return }
            let sent = record.draft
            previous = sent
            let remote: RemoteDraft
            do {
                remote = try await transport.putDraft(sent, expectedVersion: record.draftVersion)
            } catch let conflict as DraftConflict {
                var branches = conflict.conflictBranches
                if let branchId = conflict.savedConflictBranchId {
                    let saved = DraftBranch(branchId: branchId, draft: sent.synced)
                    if !branches.contains(saved) {
                        branches.append(saved)
                    }
                }
                remote = RemoteDraft(
                    draftVersion: conflict.currentVersion,
                    draft: conflict.currentDraft,
                    conflictBranches: branches
                )
            }
            try store.receive(remote, sent: sent)
            failed.remove(key)
            uploaded = true
        }
        throw CancellationError()
    }
}
