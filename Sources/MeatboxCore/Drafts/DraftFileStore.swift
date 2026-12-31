import Foundation
import os

public enum LocalDraftState: Equatable, Sendable {
    case none, unsynced, attachmentsOnly
}

struct DraftKey: Hashable, Sendable {
    let requestId: RequestId
    let revision: UInt32
}

struct DraftEditEvent: Equatable, Sendable {
    let key: DraftKey
    let syncedChanged: Bool
    let editSeq: UInt64
}

public final class DraftFileStore: Sendable {
    private struct Observers {
        weak var coordinator: DraftSyncCoordinator?
        weak var inbox: InboxStore?
        var editSeq: UInt64 = 0
        var changes: [DraftKey: UInt64] = [:]
    }

    private let observers = OSAllocatedUnfairLock(initialState: Observers())

    func observe(_ inbox: InboxStore) {
        observers.withLock { $0.inbox = inbox }
    }

    func observe(_ coordinator: DraftSyncCoordinator) {
        observers.withLock { $0.coordinator = coordinator }
    }

    var changes: [DraftKey: UInt64] {
        observers.withLock { $0.changes }
    }

    private func notify(_ event: DraftEditEvent) {
        let (coordinator, inbox) = observers.withLock { ($0.coordinator, $0.inbox) }
        if event.syncedChanged, let coordinator {
            Task { await coordinator.schedule(event.key, editSeq: event.editSeq) }
        }
        if let inbox {
            if Thread.isMainThread {
                MainActor.assumeIsolated { inbox.draftEdited(event.key) }
            } else {
                Task { @MainActor in inbox.draftEdited(event.key) }
            }
        }
    }

    public let account: AccountDirectory
    let references = OSAllocatedUnfairLock(
        initialState: [UUID: (RequestId, Set<ContentDigest>)]()
    )

    public init(account: AccountDirectory) {
        self.account = account
    }

    public func load(_ id: RequestId, revision: UInt32) throws -> LocalDraftRecord? {
        try account.readUnlocked { try loadUnlocked(id, revision: revision) }
    }

    private func loadUnlocked(_ id: RequestId, revision: UInt32) throws -> LocalDraftRecord? {
        let url = account.draft(id, revision: revision)
        let record = try account.load(LocalDraftRecord.self, at: url)
        if let draft = record?.draft {
            guard draft.accountId == account.accountId, draft.requestId == id,
                  draft.baseRevision == revision else { throw InboxError.wrongAccount }
        }
        return record
    }

    public func older(_ id: RequestId, than revision: UInt32) throws -> [LocalDraftRecord] {
        let folder = account.drafts(id)
        let names = try account.readUnlocked {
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
        try update(base, initiallyUnsynced: initiallyUnsynced, editing: true) { record in
            var next = record.draft
            try change(&next)
            guard next.matches(base) else { throw InboxError.wrongAccount }
            record.draft = next
            if let viewport {
                record.viewport = viewport
            }
        }
    }

    public func localState(_ id: RequestId, revision: UInt32) throws -> LocalDraftState {
        let current = try load(id, revision: revision)
        if current?.unsynced == true {
            return .unsynced
        }
        if current?.draft.replyAttachments.isEmpty == false {
            return .attachmentsOnly
        }
        return try older(id, than: revision).contains { !$0.draft.replyAttachments.isEmpty }
            ? .attachmentsOnly : .none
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
        account.deactivate { observers.withLock { $0 = Observers() } }
    }

    func settle(_ question: ClarificationQuestion, anchors: [AttachmentId]) throws {
        try account.coordinated { try settleUnlocked(question, anchors: anchors) }
    }

    private func settleUnlocked(_ question: ClarificationQuestion, anchors: [AttachmentId]) throws {
        let url = account.draft(question.requestId, revision: question.baseRevision)
        guard var record = try account.load(LocalDraftRecord.self, at: url),
              try !question.marks.isEmpty || (record.draft.askBackDraft == question.text
                  && record.draft.askBackAnchorIds == anchors)
        else { return }
        guard record.draft.accountId == account.accountId,
              record.draft.requestId == question.requestId,
              record.draft.baseRevision == question.baseRevision
        else { throw InboxError.wrongAccount }
        var next = record.draft
        if question.marks.isEmpty {
            next.clearAskBack()
        } else {
            next.removeMarks(question.marks)
        }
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
        _ draft: DraftDocument, initiallyUnsynced: Bool = true, editing: Bool = false,
        _ change: (inout LocalDraftRecord) throws -> Void
    ) throws -> LocalDraftRecord {
        let (saved, event) = try account.coordinated {
            try updateUnlocked(draft, initiallyUnsynced: initiallyUnsynced, editing: editing,
                               change)
        }
        if let event {
            notify(event)
        }
        return saved
    }

    @discardableResult
    private func updateUnlocked(
        _ draft: DraftDocument, initiallyUnsynced: Bool = true, editing: Bool = false,
        _ change: (inout LocalDraftRecord) throws -> Void
    ) throws -> (LocalDraftRecord, DraftEditEvent?) {
        guard draft.accountId == account.accountId else { throw InboxError.wrongAccount }
        let url = account.draft(draft.requestId, revision: draft.baseRevision)
        let existing = try account.load(LocalDraftRecord.self, at: url)
        var record = existing ?? LocalDraftRecord(draft: draft, unsynced: initiallyUnsynced)
        guard record.draft.matches(draft) else { throw InboxError.wrongAccount }
        let before = record.draft
        try change(&record)
        guard editing else {
            try account.write(record, to: url)
            return (record, nil)
        }
        var unstamped = record.draft
        unstamped.updatedAt = before.updatedAt
        let created = existing == nil
        let changed = unstamped.synced != before.synced || (created && initiallyUnsynced)
        if changed {
            record.unsynced = true
        } else {
            record.draft = unstamped
        }
        try account.write(record, to: url)
        let key = DraftKey(requestId: draft.requestId, revision: draft.baseRevision)
        let event = observers.withLock {
            $0.editSeq += 1
            if changed, $0.coordinator != nil {
                $0.changes[key] = $0.editSeq
            }
            return DraftEditEvent(key: key, syncedChanged: changed, editSeq: $0.editSeq)
        }
        return (record, event)
    }
}

extension DraftFileStore {
    func beginUpload(_ id: RequestId, revision: UInt32) throws -> LocalDraftRecord? {
        try account.coordinated {
            guard var record = try loadUnlocked(id, revision: revision), record.unsynced
            else { return nil }
            let synced = record.draft.synced
            if record.unacknowledged != synced {
                record.unacknowledged = synced
                try account.write(record, to: account.draft(id, revision: revision))
            }
            return record
        }
    }

    func acknowledge(_ remote: RemoteDraft) throws {
        let draft = remote.draft
        guard draft.accountId == account.accountId else { throw InboxError.wrongAccount }
        try account.coordinated {
            guard let saved = try loadUnlocked(draft.requestId, revision: draft.baseRevision)
            else { return }
            var record = saved
            record.acknowledge(remote)
            if record != saved {
                try account.write(record, to: account.draft(draft.requestId,
                                                            revision: draft.baseRevision))
            }
        }
    }
}
