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
    private(set) var puts: [DraftDocument] = []
    private var rejection: RequestId?
    private(set) var cancelled = 0
    private var pause: AsyncStream<Void>?
    private var losesReply = false
    private var saved: [RequestId: RemoteDraft] = [:]
    let started = AsyncStream<DraftDocument>.makeStream()

    init(_ requests: [DecisionRequest], drops: Int = 0) {
        base = ReplayTransport(MeatboxCoreTests.snapshot(requests), drops: drops)
    }

    func rejectNext(_ id: RequestId) {
        rejection = id
    }

    func loseNextReply() {
        losesReply = true
    }

    func editElsewhere(_ id: RequestId, note: String) throws {
        let current = try #require(saved[id])
        var draft = current.draft
        draft.generalNote = note
        saved[id] = RemoteDraft(draftVersion: current.draftVersion + 1, draft: draft,
                                conflictBranches: current.conflictBranches)
    }

    func pauseNext() -> AsyncStream<Void>.Continuation {
        let gate = AsyncStream<Void>.makeStream()
        pause = gate.stream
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
        let current = saved[draft.requestId]
        if let current, current.draftVersion != expectedVersion, current.draft != draft.synced {
            let branch = DraftBranch(branchId: "stale", draft: draft.synced)
            throw DraftConflict(currentVersion: current.draftVersion, currentDraft: current.draft,
                                savedConflictBranchId: branch.branchId, conflictBranches: [branch])
        }
        let reply = RemoteDraft(draftVersion: expectedVersion + 1, draft: draft.synced,
                                conflictBranches: [])
        saved[draft.requestId] = reply
        if losesReply {
            losesReply = false
            throw URLError(.cancelled)
        }
        return reply
    }
}

@MainActor @Test(arguments: [true, false], [0, 1])
func queuedActionDrainsLatestDraft(asking: Bool, drops: Int) async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let server = DraftServer([request], drops: drops)
    let clock = DraftClock()
    let engine = try SyncEngine(account: account, transport: server, draftUploadDelay: .seconds(1),
                                sleep: clock.sleep)
    let store = InboxStore(engine: engine)
    try await store.refresh()
    let surface = UUID()
    store.editHere(id, surface: surface)
    let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try store.edit(draft, viewport: DraftViewport(), surface: surface) {
        $0.generalNote = "keep"
        if asking {
            $0.askBackDraft = "Which scale?"
        }
    }
    let timer = try await clock.timer()
    #expect(store.draftNotice(for: id) == nil)
    do {
        try await store.perform {
            if asking {
                try await $0.askBack(AskBackComposerModel(text: "Which scale?"), for: request)
            } else {
                try await $0.answer(.respond("answer"), for: request)
            }
        }
        #expect(drops == 0)
    } catch URLError.networkConnectionLost {
        #expect(drops == 1)
        #expect(store.cache.journal.count == 1 && store.freshness == .stale)
        #expect(store.draftNotice(for: id) == .unsynced)
        #expect(await server.puts.isEmpty)
        try await store.refresh()
    }
    timer.finish()
    try await store.refresh()
    #expect(store.cache.journal.isEmpty && store.draftNotices.isEmpty)
    #expect(await server.puts.map(\.generalNote) == ["keep"])
    #expect(await server.puts.first?.askBackDraft == nil)
    #expect(try engine.drafts.localState(id, revision: draft.baseRevision) == .none)
}

@MainActor @Test(arguments: [SyncFreshness.stale, .unavailable])
func offlineEditsAndAccountClose(freshness: SyncFreshness) async throws {
    let requests = try Array(mixedRequests().prefix(2))
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: requests[0].authority.recipientId)
    let server = DraftServer(requests)
    let clock = DraftClock()
    var cache = InboxCache()
    try cache.reset(snapshot(requests), account: account.accountId)
    guard case var .object(saved) = try JSONValue(encoding: cache) else {
        throw InboxError.invalidMedia
    }
    if freshness == .unavailable {
        saved["cursor"] = nil
    }
    try account.write(
        JSONValue.object(saved),
        to: account.directory.appending(component: "inbox.json")
    )
    let engine = try SyncEngine(account: account, transport: server, draftUploadDelay: .seconds(1),
                                sleep: clock.sleep)
    let store = InboxStore(engine: engine)
    try await store.reload()
    #expect(store.freshness == freshness)
    let session = try DraftSession(
        request: requests[0],
        store: engine.drafts,
        sync: engine.draftSync
    )
    session.update { $0.generalNote = "offline" }
    let first = try await clock.timer()
    let id = requests[1].identity.requestId
    let surface = UUID()
    store.editHere(id, surface: surface)
    let draft = DraftDocument(request: requests[1], updatedAt: requests[1].revision.updatedAt)
    try store.edit(draft, viewport: DraftViewport(), surface: surface) { $0.generalNote = "local" }
    let second = try await clock.timer()
    #expect(store.draftNotices == [requests[0].identity.requestId: .unsynced, id: .unsynced])
    let cancelled = AsyncStream<Void>.makeStream()
    for timer in [first, second] {
        timer.onTermination = { result in
            if case .cancelled = result {
                cancelled.continuation.yield()
            }
        }
    }
    try store.close()
    try await cancelled.stream.nextValue()
    try await cancelled.stream.nextValue()
    #expect(store.draftNotices.isEmpty && store.draftRevisions.isEmpty)
    #expect(await server.puts.isEmpty)
}

@MainActor @Test func refreshLeavesNewEditsToTheirTimer() async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let server = DraftServer([request])
    let clock = DraftClock()
    let engine = try SyncEngine(account: account, transport: server, draftUploadDelay: .seconds(1),
                                sleep: clock.sleep)
    let store = InboxStore(engine: engine)
    try await store.refresh()
    let surface = UUID()
    store.editHere(id, surface: surface)
    let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try store.edit(draft, viewport: DraftViewport(), surface: surface) { $0.generalNote = "one" }
    _ = try await clock.timer()
    await server.rejectNext(id)
    await engine.draftSync?.flushAllPending()
    _ = try await server.started.stream.nextValue()
    let release = await server.pauseNext()
    let refresh = Task { try await store.refresh() }
    _ = try await server.started.stream.nextValue()
    try store.edit(draft, viewport: DraftViewport(), surface: surface) { $0.generalNote = "two" }
    let timer = try await clock.timer()
    release.finish()
    try await refresh.value
    #expect(await server.puts.map(\.generalNote) == ["one", "one"])
    #expect(store.draftNotice(for: id) == nil)
    timer.finish()
    #expect(try await server.started.stream.nextValue().generalNote == "two")
}

@MainActor @Test(arguments: [true, false])
func waitingRowKeepsDraftNotice(reject: Bool) async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let server = DraftServer([request])
    let engine = try SyncEngine(account: account, transport: server, draftUploadDelay: .seconds(1),
                                sleep: DraftClock().sleep)
    let store = InboxStore(engine: engine)
    try await store.refresh()
    let surface = UUID()
    store.editHere(id, surface: surface)
    let file = try ReplyAttachment(digest: request.revision.contentDigest, filename: "note.txt",
                                   mediaType: "text/plain", byteSize: 1)
    let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try store.edit(draft, viewport: DraftViewport(), surface: surface) {
        $0.askBackDraft = "Which scale?"
        $0.replyAttachments = [file]
    }
    if reject {
        await server.rejectNext(id)
    }
    try await store.perform {
        try await $0.askBack(AskBackComposerModel(text: "Which scale?"), for: request)
    }
    #expect(store.cache.requests[id]?.revision.state == .waitingForReply)
    #expect(store.projection.rows.first?.draftNotice == (reject ? .unsynced : .attachmentsOnly))
}

enum ExpiredReply: CaseIterable {
    case lost, refused, refusedThenEditedElsewhere
}

@Test(arguments: ExpiredReply.allCases)
func expiredFlushRecovers(reply: ExpiredReply) async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let server = DraftServer([request])
    let clock = DraftClock()
    let sync = DraftSyncCoordinator(store: store, transport: server, sleep: clock.sleep)
    let draft = blank(request)
    let lock = BackgroundLockGate { _ in {} }
    try await SharedFileLock.$scopedGate.withValue(lock) {
        try store.edit(draft) { $0.generalNote = "one" }
        _ = try await clock.timer()
        let release = await server.pauseNext()
        defer { release.finish() }
        if reply == .lost {
            await server.loseNextReply()
        }
        let flush = Task { await sync.flushAllPending() }
        _ = try await server.started.stream.nextValue()
        lock.expireAndDrain()
        flush.cancel()
        try await waitUntil("the upload to be cancelled", timeout: .seconds(2)) {
            await server.cancelled == 1
        }
        await flush.value
        #expect(await sync.failureSnapshot().failed.isEmpty)
        #expect(try store.localState(id, revision: draft.baseRevision) == .unsynced)
        lock.rearm()
        if reply != .lost {
            try store.edit(draft) { $0.generalNote = "two" }
        }
        if reply == .refusedThenEditedElsewhere {
            try await server.editElsewhere(id, note: "elsewhere")
        }
        try await sync.sync(id, revision: draft.baseRevision)
        let record = try #require(try store.load(id, revision: draft.baseRevision))
        let expected: (note: String, branches: [String]) = switch reply {
        case .lost: ("one", [])
        case .refused: ("two", [])
        case .refusedThenEditedElsewhere: ("elsewhere", ["two"])
        }
        #expect(!record.unsynced && record.draft.generalNote == expected.note)
        #expect(record.conflictBranches.map(\.draft.generalNote) == expected.branches)
    }
}

@Test(arguments: [false, true], [false, true])
func flushWaitsForActiveUpload(newerEdit: Bool, expires: Bool) async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let server = DraftServer([request])
    let clock = DraftClock()
    let sync = DraftSyncCoordinator(store: store, transport: server, sleep: clock.sleep)
    let draft = blank(request)
    try store.edit(draft) { $0.generalNote = "one" }
    let timer = try await clock.timer()
    let release = await server.pauseNext()
    defer { release.finish() }
    timer.finish()
    _ = try await server.started.stream.nextValue()
    if newerEdit {
        try store.edit(draft) { $0.generalNote = "two" }
        _ = try await clock.timer()
    }
    let returned = AsyncStream<Void>.makeStream()
    let flush = Task {
        await sync.flushAllPending()
        returned.continuation.finish()
    }
    let early = Task {
        for await _ in returned.stream {}
        return !Task.isCancelled
    }
    try await Task.sleep(for: .milliseconds(200))
    early.cancel()
    #expect(await !early.value, "flush returned during the upload")
    if expires {
        flush.cancel()
        try await waitUntil("the upload to be cancelled", timeout: .seconds(2)) {
            await server.cancelled == 1
        }
    } else {
        release.finish()
    }
    await flush.value
    let sent = newerEdit && !expires ? ["one", "two"] : ["one"]
    #expect(await server.puts.map(\.generalNote) == sent)
    let state = try store.localState(id, revision: draft.baseRevision)
    #expect(state == (newerEdit && expires ? .unsynced : .none))
}
