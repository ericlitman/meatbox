import Foundation
import os

public final class DraftFileStore: Sendable {
    public let account: AccountDirectory
    let references = OSAllocatedUnfairLock(
        initialState: [UUID: (RequestId, Set<ContentDigest>)]()
    )

    public init(account: AccountDirectory) {
        self.account = account
    }

    public func load(_ id: RequestId, revision: UInt32) throws -> LocalDraftRecord? {
        let url = account.draft(id, revision: revision)
        return try account.coordinated {
            let record = try account.load(LocalDraftRecord.self, at: url)
            if let draft = record?.draft {
                guard draft.accountId == account.accountId, draft.requestId == id,
                      draft.baseRevision == revision else { throw InboxError.wrongAccount }
            }
            return record
        }
    }

    public func older(_ id: RequestId, than revision: UInt32) throws -> [LocalDraftRecord] {
        let folder = account.drafts(id)
        let names = try account.coordinated {
            do {
                return try FileManager.default.contentsOfDirectory(atPath: folder.path)
            } catch CocoaError.fileReadNoSuchFile {
                return []
            }
        }
        let revisions = names.compactMap { name in
            UInt32(name).flatMap { String($0) == name && $0 < revision ? $0 : nil }
        }
        return revisions.sorted(by: >).compactMap { try? load(id, revision: $0) }
    }

    public func recovered(
        _ id: RequestId, below revision: UInt32, saved: LocalDraftRecord?
    ) throws -> [RecoveredDraft] {
        try RecoveredDraft.branches(of: saved, request: nil) + older(id, than: revision).flatMap {
            let base = $0.draft.baseRevision
            let stored = try? request(id, revision: base)
            return [RecoveredDraft(id: "\(base)", draft: $0.draft, request: stored)]
                + RecoveredDraft.branches(of: $0, request: stored)
        }
    }

    public func remember(_ request: DecisionRequest) throws {
        let url = requestFile(request.identity.requestId, revision: request.revision.revision)
        try account.coordinated {
            guard !FileManager.default.fileExists(atPath: url.path) else { return }
            try account.write(request, to: url)
        }
    }

    public func request(_ id: RequestId, revision: UInt32) throws -> DecisionRequest? {
        try account.coordinated {
            let file = requestFile(id, revision: revision)
            guard let saved = try account.load(DecisionRequest.self, at: file) else { return nil }
            guard saved.identity.requestId == id, saved.revision.revision == revision,
                  saved.authority.recipientId == account.accountId
            else { throw InboxError.wrongAccount }
            return saved
        }
    }

    private func requestFile(_ id: RequestId, revision: UInt32) -> URL {
        account.draft(id, revision: revision).deletingLastPathComponent()
            .appending(component: "request.json")
    }

    @discardableResult
    public func edit(
        _ draft: DraftDocument,
        viewport: DraftViewport? = nil
    ) throws -> LocalDraftRecord {
        let dirty = draft.replyAttachments.isEmpty || draft.synced != Self.blank(for: draft).synced
        return try edit(draft, viewport: viewport, initiallyUnsynced: dirty) { $0 = draft }
    }

    @discardableResult
    public func edit(
        _ base: DraftDocument,
        viewport: DraftViewport? = nil,
        change: (inout DraftDocument) throws -> Void
    ) throws -> LocalDraftRecord {
        let dirty = base.synced != Self.blank(for: base).synced
        return try edit(base, viewport: viewport, initiallyUnsynced: dirty, change: change)
    }

    private static func blank(for draft: DraftDocument) -> DraftDocument {
        DraftDocument(
            state: DraftState(accountId: draft.accountId, requestId: draft.requestId,
                              baseRevision: draft.baseRevision, viewedItemId: nil,
                              selectedChoiceId: nil, items: [], conflictCopies: []),
            updatedAt: draft.updatedAt
        )
    }

    private func edit(
        _ base: DraftDocument,
        viewport: DraftViewport?,
        initiallyUnsynced: Bool,
        change: (inout DraftDocument) throws -> Void
    ) throws -> LocalDraftRecord {
        try update(base, initiallyUnsynced: initiallyUnsynced) { record in
            var next = record.draft
            try change(&next)
            guard next.matches(base) else { throw InboxError.wrongAccount }
            var unstamped = next
            unstamped.updatedAt = record.draft.updatedAt
            if unstamped.synced == record.draft.synced {
                next = unstamped
            } else {
                record.unsynced = true
            }
            record.draft = next
            if let viewport {
                record.viewport = viewport
            }
        }
    }

    public func holdsLocalState(_ id: RequestId, revision: UInt32) throws -> Bool {
        let current = try load(id, revision: revision)
        if current?.unsynced == true {
            return true
        }
        return try (older(id, than: revision) + (current.map { [$0] } ?? []))
            .contains { !$0.draft.replyAttachments.isEmpty }
    }

    func clearReplyAttachments(
        _ id: RequestId, revision: UInt32, removing digests: Set<ContentDigest>
    ) throws {
        guard let record = try load(id, revision: revision),
              record.draft.replyAttachments.contains(where: { digests.contains($0.digest) })
        else { return }
        try update(record.draft) {
            $0.draft.replyAttachments.removeAll { digests.contains($0.digest) }
        }
    }

    func close() {
        try? account.invalidate {}
    }

    func settle(_ question: ClarificationQuestion, anchors: [AttachmentId]) throws {
        try account.coordinated { try settleUnlocked(question, anchors: anchors) }
    }

    private func settleUnlocked(_ question: ClarificationQuestion, anchors: [AttachmentId]) throws {
        let url = account.draft(question.requestId, revision: question.baseRevision)
        guard var record = try account.load(LocalDraftRecord.self, at: url),
              record.draft.askBackDraft == question.text,
              try record.draft.askBackAnchorIds == anchors
        else { return }
        guard record.draft.accountId == account.accountId,
              record.draft.requestId == question.requestId,
              record.draft.baseRevision == question.baseRevision
        else { throw InboxError.wrongAccount }
        var next = record.draft
        next.clearAskBack()
        record.unsynced = record.unsynced || record.draft.synced != next.synced
        record.draft = next
        try account.write(record, to: url)
    }

    func settle(_ pending: [AskBackSettlement]) -> [AskBackSettlement] {
        (try? account.coordinated { settleUnlocked(pending) }) ?? []
    }

    func settleUnlocked(_ pending: [AskBackSettlement]) -> [AskBackSettlement] {
        pending.filter { (try? settleUnlocked($0.question, anchors: $0.anchors)) != nil }
    }

    func receive(_ remote: RemoteDraft, sent: DraftDocument? = nil) throws {
        guard sent?.matches(remote.draft) != false
        else { throw InboxError.wrongAccount }
        try account.coordinated { try receiveUnlocked(remote, sent: sent) }
    }

    func receiveUnlocked(_ remote: RemoteDraft, sent: DraftDocument? = nil) throws {
        guard remote.conflictBranches.allSatisfy({ $0.draft.matches(remote.draft) })
        else { throw InboxError.wrongAccount }
        try updateUnlocked(remote.draft) { $0.reconcile(remote, sent: sent) }
    }

    public func saveViewport(_ viewport: DraftViewport, for draft: DraftDocument) throws {
        try update(draft, initiallyUnsynced: false) { $0.viewport = viewport }
    }

    @discardableResult
    private func update(
        _ draft: DraftDocument, initiallyUnsynced: Bool = true,
        _ change: (inout LocalDraftRecord) throws -> Void
    ) throws -> LocalDraftRecord {
        try account.coordinated {
            try updateUnlocked(draft, initiallyUnsynced: initiallyUnsynced, change)
        }
    }

    @discardableResult
    private func updateUnlocked(
        _ draft: DraftDocument, initiallyUnsynced: Bool = true,
        _ change: (inout LocalDraftRecord) throws -> Void
    ) throws -> LocalDraftRecord {
        guard draft.accountId == account.accountId else { throw InboxError.wrongAccount }
        let url = account.draft(draft.requestId, revision: draft.baseRevision)
        var record = try account.load(LocalDraftRecord.self, at: url)
            ?? LocalDraftRecord(draft: draft, unsynced: initiallyUnsynced)
        guard record.draft.matches(draft) else { throw InboxError.wrongAccount }
        try change(&record)
        try account.write(record, to: url)
        return record
    }
}

public protocol DraftTransport: Sendable {
    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) async throws -> RemoteDraft
}

public actor DraftSyncCoordinator {
    private let store: DraftFileStore
    private let transport: any DraftTransport
    private var sending: [URL: Task<Void, Error>] = [:]

    public init(store: DraftFileStore, transport: any DraftTransport) {
        self.store = store
        self.transport = transport
    }

    public func sync(_ id: RequestId, revision: UInt32) async throws {
        let key = store.account.draft(id, revision: revision)
        while let active = sending[key] {
            try await active.value
        }
        let task = Task {
            defer { sending[key] = nil }
            try await upload(id, revision: revision)
        }
        sending[key] = task
        try await task.value
    }

    private func upload(_ id: RequestId, revision: UInt32) async throws {
        var previous: DraftDocument?
        while let record = try store.load(id, revision: revision), record.unsynced {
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
        }
    }
}
