import Foundation
@testable import MeatboxCore
import Testing

struct DraftClock: Sendable {
    let ticks = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()

    func sleep(_ delay: Duration) async throws {
        #expect(delay == .seconds(1))
        let gate = AsyncStream<Void>.makeStream()
        ticks.continuation.yield(gate.continuation)
        for await _ in gate.stream {
            break
        }
        try Task.checkCancellation()
    }

    func timer() async throws -> AsyncStream<Void>.Continuation {
        try await ticks.stream.nextValue()
    }
}

extension AsyncStream {
    func nextValue() async throws -> Element {
        var iterator = makeAsyncIterator()
        return try #require(await iterator.next())
    }
}

actor DraftServer: InboxTransport, DraftTransport {
    enum Loss {
        case request, reply
    }

    private(set) var puts: [DraftDocument] = []
    private var rejection: RequestId?
    private(set) var cancelled = 0
    private var pause: AsyncStream<Void>?
    private(set) var reads = 0
    private var readPause: AsyncStream<Void>?
    private var loss: Loss?
    private var saved: [RequestId: RemoteDraft] = [:]
    let started = AsyncStream<DraftDocument>.makeStream()

    init(_ requests: [DecisionRequest], drops: Int = 0) {
        base = ReplayTransport(MeatboxCoreTests.snapshot(requests), drops: drops)
    }

    func rejectNext(_ id: RequestId) {
        rejection = id
    }

    func loseNext(_ loss: Loss) {
        self.loss = loss
    }

    func editElsewhere(_ draft: DraftDocument) {
        save(draft)
    }

    func branchElsewhere(_ draft: DraftDocument) throws -> RemoteDraft {
        _ = addBranch(draft, expectedVersion: 0)
        return try #require(saved[draft.requestId])
    }

    private func save(_ draft: DraftDocument) {
        let current = saved[draft.requestId]
        saved[draft.requestId] = RemoteDraft(draftVersion: (current?.draftVersion ?? 0) + 1,
                                             draft: draft.synced,
                                             conflictBranches: current?.conflictBranches ?? [])
    }

    private func addBranch(_ draft: DraftDocument, expectedVersion: UInt64) -> String {
        let edit = ContentDigest(hashing: "\(expectedVersion) \(draft.synced)")
        let branch = DraftBranch(branchId: "conflict_\(edit.stringValue)", draft: draft.synced)
        if let current = saved[draft.requestId], !current.conflictBranches.contains(branch) {
            saved[draft.requestId] = RemoteDraft(
                draftVersion: current.draftVersion, draft: current.draft,
                conflictBranches: current.conflictBranches + [branch]
            )
        }
        return branch.branchId
    }

    func pauseNext() -> AsyncStream<Void>.Continuation {
        let gate = AsyncStream<Void>.makeStream()
        pause = gate.stream
        return gate.continuation
    }

    func pauseNextRead() -> AsyncStream<Void>.Continuation {
        let gate = AsyncStream<Void>.makeStream()
        readPause = gate.stream
        return gate.continuation
    }

    let base: ReplayTransport
    nonisolated var accountId: AccountId? {
        base.accountId
    }

    func snapshot() async -> SyncSnapshot {
        await base.snapshot()
    }

    func changes(cursor: UInt64) async throws -> SyncPage {
        try await base.changes(cursor: cursor)
    }

    func config(etag: String?) async throws -> (config: InboxConfig, etag: String)? {
        try await base.config(etag: etag)
    }

    func submit(_ pending: PendingSubmission) async throws -> SubmissionReceipt {
        try await base.submit(pending)
    }

    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) async throws -> RemoteDraft {
        puts.append(draft.synced)
        let gate = pause
        pause = nil
        started.continuation.yield(draft)
        if let gate {
            for await _ in gate {
                break
            }
        }
        if Task.isCancelled {
            cancelled += 1
        }
        if rejection == draft.requestId {
            rejection = nil
            throw InboxError.rejected(404, "not_found")
        }
        let lost = loss
        loss = nil
        if lost == .request {
            throw URLError(.cancelled)
        }
        let result = Result { try commit(draft, expectedVersion: expectedVersion) }
        if lost == .reply {
            throw URLError(.cancelled)
        }
        return try result.get()
    }

    private func commit(_ draft: DraftDocument, expectedVersion: UInt64) throws -> RemoteDraft {
        if let current = saved[draft.requestId], current.draftVersion != expectedVersion {
            if current.draft != draft.synced {
                let branchId = addBranch(draft, expectedVersion: expectedVersion)
                throw DraftConflict(
                    currentVersion: current.draftVersion, currentDraft: current.draft,
                    savedConflictBranchId: branchId,
                    conflictBranches: saved[draft.requestId]?.conflictBranches ?? []
                )
            }
        } else {
            save(draft)
        }
        return try #require(saved[draft.requestId])
    }

    func getDraft(_ id: RequestId, baseRevision: UInt32) async throws -> RemoteDraft? {
        reads += 1
        let current = saved[id].flatMap { $0.draft.baseRevision == baseRevision ? $0 : nil }
        let gate = readPause
        readPause = nil
        if let gate {
            for await _ in gate {
                break
            }
        }
        try Task.checkCancellation()
        return current
    }
}
