import Foundation
@testable import MeatboxCore
import Testing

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

struct LostUpload: CustomTestStringConvertible {
    enum Failure {
        case request, reply, save
    }

    let testDescription: String
    let failure: Failure
    var relaunches = false
    var newer: String?
    var elsewhere: String?
    let draft: String
    var branches: [String] = []

    static let all = [
        Self(testDescription: "reply lost, unchanged", failure: .reply, draft: "one"),
        Self(testDescription: "reply lost, newer edit", failure: .reply, newer: "two",
             draft: "two"),
        Self(testDescription: "reply lost, relaunched, newer edit", failure: .reply,
             relaunches: true, newer: "two", draft: "two"),
        Self(testDescription: "save refused, newer edit", failure: .save, newer: "two",
             draft: "two"),
        Self(testDescription: "never landed, edited elsewhere", failure: .request,
             elsewhere: "elsewhere", draft: "elsewhere", branches: ["one"]),
        Self(testDescription: "never landed, newer edit", failure: .request, newer: "two",
             draft: "two"),
        Self(testDescription: "reply lost, edited elsewhere, newer edit", failure: .reply,
             newer: "two", elsewhere: "elsewhere", draft: "elsewhere", branches: ["two"]),
    ]
}

@Test(arguments: LostUpload.all)
func lostUploadRecovers(lost: LostUpload) async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    var store = DraftFileStore(account: account)
    let server = DraftServer([request])
    let clock = DraftClock()
    var sync = DraftSyncCoordinator(store: store, transport: server, sleep: clock.sleep)
    var draft = blank(request)
    let lock = BackgroundLockGate { _ in {} }
    try await SharedFileLock.$scopedGate.withValue(lock) {
        try store.edit(draft) { $0.generalNote = "one" }
        _ = try await clock.timer()
        try await loseUpload(lost.failure, sync: sync, server: server, lock: lock)
        #expect(await sync.failureSnapshot().failed.isEmpty)
        #expect(try store.localState(id, revision: draft.baseRevision) == .unsynced)
        lock.rearm()
        if lost.relaunches {
            store = DraftFileStore(account: account)
            sync = DraftSyncCoordinator(store: store, transport: server, sleep: clock.sleep)
        }
        if let newer = lost.newer {
            try store.edit(draft) { $0.generalNote = newer }
        }
        if let elsewhere = lost.elsewhere {
            draft.generalNote = elsewhere
            await server.editElsewhere(draft)
        }
        try await sync.sync(id, revision: draft.baseRevision)
        let record = try #require(try store.load(id, revision: draft.baseRevision))
        #expect(!record.unsynced && record.draft.generalNote == lost.draft)
        #expect(record.conflictBranches.map(\.draft.generalNote) == lost.branches)
    }
}

private func loseUpload(
    _ failure: LostUpload.Failure, sync: DraftSyncCoordinator, server: DraftServer,
    lock: BackgroundLockGate
) async throws {
    let release = await server.pauseNext()
    defer { release.finish() }
    switch failure {
    case .request: await server.loseNext(.request)
    case .reply: await server.loseNext(.reply)
    case .save: break
    }
    let flush = Task { await sync.flushAllPending() }
    _ = try await server.started.stream.nextValue()
    lock.expireAndDrain()
    if failure == .save {
        release.finish()
    } else {
        flush.cancel()
        try await waitUntil("the upload to be cancelled", timeout: .seconds(2)) {
            await server.cancelled == 1
        }
    }
    await flush.value
}

@Test(arguments: [false, true])
func recoveryKeepsPulledBranch(pullsDuringRead: Bool) async throws {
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
        try await loseUpload(.save, sync: sync, server: server, lock: lock)
        lock.rearm()
        try store.edit(draft) { $0.generalNote = "two" }
        var other = draft
        other.generalNote = "branch"
        let releasePut = await server.pauseNext()
        let releaseRead = await server.pauseNextRead()
        defer {
            releaseRead.finish()
            releasePut.finish()
        }
        if !pullsDuringRead {
            try await store.receive(server.branchElsewhere(other))
        }
        let recovery = Task { try await sync.sync(id, revision: draft.baseRevision) }
        if pullsDuringRead {
            try await waitUntil("the draft to be read", timeout: .seconds(2)) {
                await server.reads == 1
            }
            try await store.receive(server.branchElsewhere(other))
            releaseRead.finish()
        }
        _ = try await server.started.stream.nextValue()
        let uploading = try store.load(id, revision: draft.baseRevision)
        #expect(uploading?.conflictBranches.map(\.draft.generalNote) == ["branch"])
        releasePut.finish()
        try await recovery.value
        let record = try #require(try store.load(id, revision: draft.baseRevision))
        #expect(!record.unsynced && record.draft.generalNote == "two")
        #expect(record.conflictBranches.map(\.draft.generalNote) == ["branch"])
    }
}

@Test func closedGateSendsNoUpload() async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let server = DraftServer([request])
    let sync = DraftSyncCoordinator(store: store, transport: server, sleep: DraftClock().sleep)
    let draft = blank(request)
    try store.edit(draft) { $0.generalNote = "one" }
    let lock = BackgroundLockGate { _ in {} }
    lock.expireAndDrain()
    try await SharedFileLock.$scopedGate.withValue(lock) {
        await #expect(throws: SharedFileLockError.backgroundSuspended) {
            try await sync.sync(id, revision: draft.baseRevision)
        }
        #expect(await server.puts.isEmpty)
        #expect(await sync.failureSnapshot().failed.isEmpty)
        lock.rearm()
        try await sync.sync(id, revision: draft.baseRevision)
    }
    #expect(await server.puts.map(\.generalNote) == ["one"])
    #expect(await server.reads == 0)
}

@Test func legacyDraftRecordDecodes() throws {
    let record = try LocalDraftRecord(draft: blank(mixedRequests()[1]))
    guard case var .object(saved) = try JSONValue(encoding: record) else {
        throw InboxError.invalidMedia
    }
    saved["unacknowledged"] = nil
    let legacy = try JSONEncoder().encode(JSONValue.object(saved))
    let decoded = try JSONDecoder().decode(LocalDraftRecord.self, from: legacy)
    #expect(decoded == record && decoded.unacknowledged == nil)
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
