import Foundation
import os

public final class DraftFileStore: Sendable {
    let account: AccountDirectory
    private let edits = OSAllocatedUnfairLock(initialState: [URL: LocalDraftRecord]())

    public init(account: AccountDirectory) {
        self.account = account
    }

    public func load(_ id: RequestId, revision: UInt32) throws -> LocalDraftRecord? {
        let url = account.draft(id, revision: revision)
        return try account.access {
            try edits.withLock { pending in
                let record = try pending[url] ?? account.load(LocalDraftRecord.self, at: url)
                if let draft = record?.draft {
                    guard draft.accountId == account.accountId, draft.requestId == id,
                          draft.baseRevision == revision else { throw InboxError.wrongAccount }
                }
                return record
            }
        }
    }

    public func edit(_ draft: DraftDocument, viewport: DraftViewport? = nil) throws {
        try update(draft) { record in
            if record.draft != draft.synced {
                record.draft = draft.synced
                record.unsynced = true
            }
            if let viewport {
                record.viewport = viewport
            }
        }
    }

    public func flushNow() throws {
        try account.access(writeEdits)
    }

    func close() throws {
        try account.invalidate(after: writeEdits)
    }

    private func writeEdits() throws {
        try edits.withLock { pending in
            for (url, record) in pending {
                try account.write(record, to: url)
            }
            pending.removeAll()
        }
    }

    func receive(_ remote: RemoteDraft, sent: DraftDocument? = nil) throws {
        guard sent?.matches(remote.draft) != false,
              remote.conflictBranches.allSatisfy({ $0.draft.matches(remote.draft) })
        else { throw InboxError.wrongAccount }
        try update(remote.draft) { $0.reconcile(remote, sent: sent) }
        try flushNow()
    }

    private func update(
        _ draft: DraftDocument,
        _ change: @Sendable (inout LocalDraftRecord) -> Void
    ) throws {
        guard draft.accountId == account.accountId else { throw InboxError.wrongAccount }
        let url = account.draft(draft.requestId, revision: draft.baseRevision)
        try account.access {
            try edits.withLock { pending in
                var record = try pending[url] ?? account.load(LocalDraftRecord.self, at: url)
                    ?? LocalDraftRecord(draft: draft.synced)
                guard record.draft.matches(draft) else { throw InboxError.wrongAccount }
                change(&record)
                pending[url] = record
            }
        }
    }
}

public protocol DraftTransport: Sendable {
    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) async throws -> RemoteDraft
}

public actor DraftSyncCoordinator {
    private let store: DraftFileStore
    private let transport: any DraftTransport
    private var uploads: [URL: Task<Void, Error>] = [:]
    private var sending: Set<URL> = []

    public init(store: DraftFileStore, transport: any DraftTransport) {
        self.store = store
        self.transport = transport
    }

    @discardableResult
    public func schedule(_ draft: DraftDocument, delay: Duration) throws -> Task<Void, Error> {
        try store.edit(draft)
        let key = store.account.draft(draft.requestId, revision: draft.baseRevision)
        let previous = uploads[key]
        previous?.cancel()
        let task = Task {
            _ = await previous?.result
            try await Task.sleep(for: delay)
            try await sync(draft.requestId, revision: draft.baseRevision)
        }
        uploads[key] = task
        return task
    }

    public func sync(_ id: RequestId, revision: UInt32) async throws {
        let key = store.account.draft(id, revision: revision)
        guard sending.insert(key).inserted else { return }
        defer { sending.remove(key) }
        try store.flushNow()
        guard let record = try store.load(id, revision: revision), record.unsynced else { return }
        let sent = record.draft
        let remote: RemoteDraft
        do {
            remote = try await transport.putDraft(sent, expectedVersion: record.draftVersion)
        } catch let conflict as DraftConflict {
            var branches = conflict.conflictBranches
            let saved = DraftBranch(branchId: conflict.savedConflictBranchId, draft: sent)
            if !branches.contains(saved) {
                branches.append(saved)
            }
            remote = RemoteDraft(
                draftVersion: conflict.currentVersion,
                draft: conflict.currentDraft,
                conflictBranches: branches
            )
        }
        try store.receive(remote, sent: sent)
    }
}
