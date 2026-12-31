import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private struct CompetingDraft: DraftTransport {
    let other: String

    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) throws -> RemoteDraft {
        var current = draft.synced
        current.generalNote = other
        throw DraftConflict(currentVersion: expectedVersion + 1, currentDraft: current,
                            savedConflictBranchId: "local", conflictBranches: [])
    }
}

private struct NewerEditDuringUpload: DraftTransport {
    let store: DraftFileStore
    let newer: DraftDocument

    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) throws -> RemoteDraft {
        if draft != newer {
            try store.edit(newer)
        }
        return RemoteDraft(draftVersion: expectedVersion + 1, draft: draft.synced,
                           conflictBranches: [])
    }
}

@Test func draftConflictPreservation() async throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let notes = Gen.string(charset: .unicode)
    try await checkAsyncProperty(notes, seed: 12, maxRuns: 24) { context, note in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let store = DraftFileStore(account: account)
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = note
        draft.selectedChoiceId = "fast"
        draft.askBackDraft = "ask"
        draft.items = try [ItemDraft(itemId: "review",
                                     attachmentDigest: request.revision.contentDigest,
                                     note: nil, pins: [], viewport: NormalizedPoint(
                                         x: 0.5,
                                         y: 0.25
                                     ),
                                     playheadMs: nil, ratingDraft: nil)]
        var viewport = DraftViewport()
        viewport.viewedItemId = "review"
        try store.edit(draft, viewport: viewport)
        let reopened = DraftFileStore(account: account)
        let loaded = try reopened.load(id, revision: 1)
        try context.assert(loaded?.draft == draft && loaded?.viewport == viewport)
        var peer = draft.synced
        peer.askBackDraft = nil
        try reopened.receive(RemoteDraft(draftVersion: 1, draft: peer, conflictBranches: []))
        let pulled = try reopened.load(id, revision: 1)
        try context.assert(pulled?.draft == draft && pulled?.draftVersion == 0)
        let coordinator = DraftSyncCoordinator(
            store: reopened,
            transport: CompetingDraft(other: "peer")
        )
        try await coordinator.sync(id, revision: 1)
        let recovered = try DraftFileStore(account: account).load(id, revision: 1)
        try context.assert(recovered?.draft.generalNote == "peer" && recovered?.draftVersion == 1)
        try context.assert(recovered?.conflictBranches.map(\.draft) == [draft.synced])
        try context.assert(recovered?.viewport == viewport && recovered?.unsynced == false)
        let current = try #require(recovered?.draft)
        try reopened.receive(RemoteDraft(draftVersion: 1, draft: current, conflictBranches: []))
        let pruned = try reopened.load(id, revision: 1)
        try context.assert(pruned?.conflictBranches.isEmpty == true)
        let next = try reopened.load(id, revision: 2)
        try context.assert(next == nil)
        let encoded = try JSONValue(encoding: draft)
        try context.assert(encoded["viewedItemId"] == nil && encoded["viewport"] == nil)
    }
}

@Test func draftUploadSendsNewerEdit() async throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let notes = Gen.string(charset: .unicode)
    try await checkAsyncProperty(notes, seed: 18, maxRuns: 12) { context, note in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let store = DraftFileStore(account: account)
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = note
        var newer = draft
        newer.askBackDraft = "newer"
        try store.edit(draft)
        let upload = NewerEditDuringUpload(store: store, newer: newer)
        try await DraftSyncCoordinator(store: store, transport: upload).sync(id, revision: 1)
        let record = try store.load(id, revision: 1)
        try context.assert(record?.draft == newer && record?.unsynced == false)
        try context.assert(record?.draftVersion == 2)
    }
}

@Test func accountIsolation() async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    try await checkAsyncProperty(Gen.int(in: 0 ... 9999), seed: 13, maxRuns: 24) { context, seed in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let other = try AccountDirectory(root: root, accountId: AccountId("../account/\(seed)"))
        let server = ReplayTransport(snapshot([request]))
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()
        try await InboxActionController(engine: engine).answer(.respond("text"), for: request)
        let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        try engine.drafts.edit(draft)
        let digest = request.revision.contentDigest
        let blob = account.blob(digest)
        try account.write(seed, to: blob)
        let media = try JSONDecoder().decode(PresentMedia.self, from: JSONEncoder().encode(
            JSONValue.object(["digest": .string(digest.stringValue), "byteSize": .number(4)])
        ))
        let transport = try HTTPInboxTransport(
            endpoint: #require(URL(string: "http://127.0.0.1:9")), account: account,
            publicKeyEd25519: Data(repeating: 9, count: 32).base64URL,
            credentials: InMemoryCredentialStore()
        )
        let attachments = try AttachmentStore(transport: transport, byteLimit: 1024)
        let corrupt = try? await attachments.file(for: media)
        try context.assert(corrupt == nil && !FileManager.default.fileExists(atPath: blob.path))
        let twin = AccountDirectory(root: root, accountId: account.accountId)
        engine.drafts.close()
        let inactive = try? await engine.current()
        let late = try? engine.drafts.load(id, revision: 1)
        let orphaned = try? twin.access { true }
        let reopened = try? AccountDirectory(root: root, accountId: account.accountId)
            .access { true }
        try context.assert(inactive == nil && late == nil && orphaned == nil && reopened == true)
        let mismatched = try? SyncEngine(account: other, transport: server)
        try context.assert(mismatched == nil)
        let foreign = ReplayTransport(snapshot([request]), account: other.accountId)
        let empty = try SyncEngine(account: other, transport: foreign)
        let cache = try await empty.current().0
        let newDraft = try empty.drafts.load(id, revision: 1)
        try context.assert(cache.requests.isEmpty && cache.journal.isEmpty && newDraft == nil)
        try context.assert(!FileManager.default.fileExists(atPath: other.blob(digest).path))
        do {
            try await empty.synchronize()
            throw ContractError.invalid("expected rejection")
        } catch InboxError.wrongAccount {}
    }
}

private struct FailingUpload: DraftTransport {
    let started: AsyncStream<Void>.Continuation

    func putDraft(_: DraftDocument, expectedVersion _: UInt64) async throws -> RemoteDraft {
        started.yield()
        try await Task.sleep(for: .milliseconds(200))
        throw URLError(.networkConnectionLost)
    }
}

@Test func competingUploadSeesFailure() async throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    try store.edit(DraftDocument(request: request, updatedAt: request.revision.updatedAt))
    let (started, signal) = AsyncStream<Void>.makeStream()
    let coordinator = DraftSyncCoordinator(store: store, transport: FailingUpload(started: signal))
    let active = Task { try await coordinator.sync(id, revision: 1) }
    for await _ in started {
        break
    }
    let competing: Void? = try? await coordinator.sync(id, revision: 1)
    let first: Void? = try? await active.value
    #expect(competing == nil && first == nil)
}

@Test func lateUploadReplyKeepsNewerRemote() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    var local = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try store.edit(local)
    try store.receive(RemoteDraft(draftVersion: 1, draft: local, conflictBranches: []),
                      sent: local)
    local.generalNote = "local"
    try store.edit(local)
    var peer = local
    peer.generalNote = "peer"
    let branch = DraftBranch(branchId: "peer", draft: peer)
    try store.receive(RemoteDraft(draftVersion: 2, draft: peer, conflictBranches: [branch]))
    try store.receive(RemoteDraft(draftVersion: 1, draft: local, conflictBranches: []),
                      sent: local)
    let record = try store.load(id, revision: 1)
    #expect(record?.unsynced == true && record?.draftVersion == 1)
    #expect(record?.conflictBranches == [branch])
}

@Test func peerEditKeepsLocalDraftState() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.items = try [ItemDraft(itemId: "review", attachmentDigest: request.revision.contentDigest,
                                 note: nil, pins: [], viewport: NormalizedPoint(x: 0.5, y: 0.25),
                                 playheadMs: nil, ratingDraft: nil)]
    let file = try ReplyAttachment(
        digest: ContentDigest("sha256:" + String(repeating: "a", count: 64)),
        filename: "chart.png",
        mediaType: "image/png",
        byteSize: 1
    )
    draft.replyAttachments = [file]
    #expect(draft.synced.replyAttachments.isEmpty)
    try store.edit(draft)
    try store.receive(RemoteDraft(draftVersion: 1, draft: draft.synced, conflictBranches: []),
                      sent: draft)
    var peer = draft.synced
    peer.generalNote = "peer"
    try store.receive(RemoteDraft(draftVersion: 2, draft: peer, conflictBranches: []))
    let record = try store.load(id, revision: 1)
    #expect(record?.draft.generalNote == "peer")
    #expect(record?.draft.items.first?.viewport == draft.items.first?.viewport)
    #expect(record?.draft.replyAttachments == [file])
    let later = try Timestamp("2030-01-01T00:00:00Z")
    let cleared = try store.edit(#require(record).draft) {
        $0.replyAttachments = []
        $0.updatedAt = later
    }
    #expect(!cleared.unsynced && cleared.draft.updatedAt == record?.draft.updatedAt)
}

@Test func staleFieldEditKeepsNewerSyncedFields() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let stale = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    var remote = stale
    remote.selectedChoiceId = "fast"
    remote.scopeExtensions = ["remote"]
    try store.receive(RemoteDraft(draftVersion: 1, draft: remote, conflictBranches: []))
    let edited = try store.edit(stale) { draft in
        draft.generalNote = "local"
        draft.scopeExtensions.append("local")
    }
    #expect(edited.draft.selectedChoiceId == "fast")
    #expect(edited.draft.scopeExtensions == ["remote", "local"])
    #expect(edited.draft.generalNote == "local")
    #expect(edited.unsynced && edited.draftVersion == 1)
    #expect(try store.load(id, revision: 1) == edited)
}

@Test func rejectedFieldEditLeavesDraftUnchanged() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.generalNote = "kept"
    let saved = try store.edit(draft)
    #expect(throws: CancellationError.self) {
        try store.edit(draft) { next in
            next.generalNote = "dropped"
            throw CancellationError()
        }
    }
    let other = try mixedRequests()[1]
    #expect(throws: InboxError.self) {
        try store.edit(draft) { next in
            next = DraftDocument(request: other, updatedAt: other.revision.updatedAt)
        }
    }
    #expect(try store.load(id, revision: 1) == saved)
}

@Test(arguments: [true, false])
func settledEditSurvivesEarlierUpload(fails: Bool) async throws {
    let request = try mixedRequests()[1]
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let server = DraftServer([request])
    let clock = DraftClock()
    let sync = DraftSyncCoordinator(store: store, transport: server, sleep: clock.sleep)
    let updates = AsyncStream<DraftSyncUpdate>.makeStream()
    await sync.setUpdateHandler { updates.continuation.yield($0) }
    let release = await server.pauseNext()
    if fails {
        await server.rejectNext(request.identity.requestId)
    }
    let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try store.edit(draft) { $0.generalNote = "first" }
    try await clock.timer().finish()
    _ = try await server.started.stream.nextValue()
    try store.edit(draft) { $0.generalNote = "second" }
    let timer = try await clock.timer()
    if fails {
        timer.finish()
    }
    release.finish()
    let first = try await updates.stream.nextValue()
    #expect(first.failed == fails)
    if !fails {
        #expect(await server.puts.count == 1)
        timer.finish()
    }
    let second = try await updates.stream.nextValue()
    #expect(second.synced && !second.failed && second.seq > first.seq)
    #expect(await server.puts.map(\.generalNote) == ["first", "second"])
    #expect(try store.localState(draft.requestId, revision: draft.baseRevision) == .none)
}

@Test func independentDraftDeadlines() async throws {
    let requests = try Array(mixedRequests().prefix(2))
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: requests[0].authority.recipientId)
    let clock = DraftClock()
    let server = DraftServer(requests)
    let engine = try SyncEngine(account: account, transport: server, draftUploadDelay: .seconds(1),
                                sleep: clock.sleep)
    try await engine.synchronize()
    let drafts = requests.map { DraftDocument(request: $0, updatedAt: $0.revision.updatedAt) }
    try engine.drafts.edit(drafts[0]) { $0.generalNote = "a" }
    let cancelled = try await clock.timer()
    try engine.drafts.edit(drafts[1]) { $0.generalNote = "b" }
    let independent = try await clock.timer()
    try engine.drafts.edit(drafts[0]) { $0.generalNote = "abc" }
    let last = try await clock.timer()
    cancelled.finish()
    try await engine.synchronize()
    #expect(await server.puts.isEmpty)
    independent.finish()
    #expect(try await server.started.stream.nextValue().generalNote == "b")
    let release = await server.pauseNext()
    let flush = Task { await engine.draftSync?.flushAllPending() }
    #expect(try await server.started.stream.nextValue().generalNote == "abc")
    last.finish()
    async let refresh: Void = engine.synchronize()
    async let joined: Void? = engine.draftSync?.flushPending(
        drafts[0].requestId, revision: drafts[0].baseRevision
    )
    release.finish()
    await flush.value
    await joined
    try await refresh
    #expect(await server.puts.map(\.generalNote) == ["b", "abc"])
}
