import Foundation
@testable import MeatboxCore
import os
import Testing

private struct Offline: DraftTransport {
    func putDraft(_: DraftDocument, expectedVersion _: UInt64) throws -> RemoteDraft {
        throw URLError(.notConnectedToInternet)
    }
}

private final class Peer: DraftTransport {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let entered: AsyncStream<Void>.Continuation
    let release: AsyncStream<Void>
    let gated: Bool
    let peerNote: String?

    init(gated: Bool = false, peerNote: String? = nil) {
        (_, entered) = AsyncStream.makeStream(of: Void.self)
        (release, _) = AsyncStream.makeStream(of: Void.self)
        self.gated = gated
        self.peerNote = peerNote
    }

    init(entered: AsyncStream<Void>.Continuation, release: AsyncStream<Void>) {
        self.entered = entered
        self.release = release
        gated = true
        peerNote = nil
    }

    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) async throws -> RemoteDraft {
        let call = calls.withLock { count in
            count += 1
            return count
        }
        if gated, call == 1 {
            entered.yield()
            for await _ in release {
                break
            }
        }
        var merged = draft.synced
        if let peerNote {
            merged.askBackDraft = peerNote
        }
        return RemoteDraft(draftVersion: expectedVersion + 1, draft: merged, conflictBranches: [])
    }
}

private struct Stalled: DraftTransport {
    let entered: AsyncStream<Void>.Continuation
    let release: AsyncStream<Void>

    func putDraft(_: DraftDocument, expectedVersion _: UInt64) async throws -> RemoteDraft {
        entered.yield()
        for await _ in release {
            break
        }
        throw URLError(.notConnectedToInternet)
    }
}

private struct Fixture {
    let request: DecisionRequest
    let root = testDirectory()
    let account: AccountDirectory
    let store: DraftFileStore

    init() throws {
        request = try #require(mixedRequests().first)
        account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        store = DraftFileStore(account: account)
    }

    func stored() throws -> LocalDraftRecord {
        try #require(try store.load(request.identity.requestId,
                                    revision: request.revision.revision))
    }
}

@MainActor @Test func failedSaveKeepsEditForNextSave() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let sync = DraftSyncCoordinator(store: fixture.store, transport: Offline())
    let session = try DraftSession(request: fixture.request, store: fixture.store, sync: sync)
    let path = fixture.account.draft(fixture.request.identity.requestId,
                                     revision: fixture.request.revision.revision)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    session.update { $0.generalNote = "first" }
    #expect(session.status == "Couldn’t save progress.")
    #expect(session.document.generalNote == "first")
    try FileManager.default.removeItem(at: path)
    session.update { $0.askBackDraft = "second" }
    #expect(session.status == nil)
    let stored = try fixture.stored().draft
    #expect(stored.generalNote == "first" && stored.askBackDraft == "second")
}

@MainActor @Test func syncFinishingDuringEditLosesNothing() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (entered, enter) = AsyncStream.makeStream(of: Void.self)
    let (release, open) = AsyncStream.makeStream(of: Void.self)
    let peer = Peer(entered: enter, release: release)
    let sync = DraftSyncCoordinator(store: fixture.store, transport: peer)
    let session = try DraftSession(request: fixture.request, store: fixture.store, sync: sync)
    session.update { $0.generalNote = "first" }
    let flushing = Task { await session.flush() }
    for await _ in entered {
        break
    }
    session.update { $0.askBackDraft = "second" }
    open.yield()
    await flushing.value
    let stored = try fixture.stored()
    for document in [session.document, stored.draft] {
        #expect(document.generalNote == "first" && document.askBackDraft == "second")
    }
    #expect(!stored.unsynced && peer.calls.withLock { $0 } == 2)
}

@MainActor @Test func peerValueIsNeverWrittenBackAsLocalEdit() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let peer = Peer(peerNote: "peer")
    let sync = DraftSyncCoordinator(store: fixture.store, transport: peer)
    let session = try DraftSession(request: fixture.request, store: fixture.store, sync: sync)
    session.update { $0.generalNote = "mine" }
    await session.flush()
    #expect(session.document.askBackDraft == "peer" && session.document.generalNote == "mine")
    #expect(try !fixture.stored().unsynced)
    await session.flush()
    #expect(peer.calls.withLock { $0 } == 1)
}

@MainActor @Test func failedLocalSaveDuringFlushIsNotReportedAsSaved() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let sync = DraftSyncCoordinator(store: fixture.store, transport: Offline())
    let session = try DraftSession(request: fixture.request, store: fixture.store, sync: sync)
    let path = fixture.account.draft(fixture.request.identity.requestId,
                                     revision: fixture.request.revision.revision)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    session.update { $0.generalNote = "first" }
    await session.flush()
    #expect(session.status == "Couldn’t save progress.")
    #expect(session.document.generalNote == "first")
}

@MainActor @Test func editThatChangesDraftIdentityIsRejected() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let other = try #require(mixedRequests().first {
        $0.identity.requestId != fixture.request.identity.requestId
    })
    let foreign = try DraftDocument(request: other, updatedAt: Timestamp.instant(Date()))
    let sync = DraftSyncCoordinator(store: fixture.store, transport: Offline())
    let session = try DraftSession(request: fixture.request, store: fixture.store, sync: sync)
    session.update { $0.generalNote = "first" }
    let path = fixture.account.draft(fixture.request.identity.requestId,
                                     revision: fixture.request.revision.revision)
    let before = try Data(contentsOf: path)
    session.update { $0 = foreign }
    #expect(session.status == "Couldn’t save progress.")
    #expect(try Data(contentsOf: path) == before)
    #expect(session.document.requestId == fixture.request.identity.requestId)
    session.update { $0.askBackDraft = "second" }
    await session.flush()
    #expect(session.status == nil)
    let stored = try fixture.stored().draft
    #expect(stored.generalNote == "first" && stored.askBackDraft == "second")
}

@MainActor @Test func sessionRefusesAnotherAccountsStore() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    var draft = DraftDocument(
        request: fixture.request,
        updatedAt: fixture.request.revision.updatedAt
    )
    draft.generalNote = "account A"
    try fixture.store.edit(draft)
    let other = try altered(fixture.request, field: "authority", key: "recipientId",
                            value: .string("account-b"))
    let sync = DraftSyncCoordinator(store: fixture.store, transport: Offline())
    #expect(throws: InboxError.wrongAccount) {
        _ = try DraftSession(request: other, store: fixture.store, sync: sync)
    }
}

@MainActor @Test func failedSyncKeepsLocalSaveFailure() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (entered, enter) = AsyncStream.makeStream(of: Void.self)
    let (release, open) = AsyncStream.makeStream(of: Void.self)
    let sync = DraftSyncCoordinator(store: fixture.store,
                                    transport: Stalled(entered: enter, release: release))
    let session = try DraftSession(request: fixture.request, store: fixture.store, sync: sync)
    session.update { $0.generalNote = "first" }
    let flushing = Task { await session.flush() }
    for await _ in entered {
        break
    }
    fixture.store.close()
    session.update { $0.askBackDraft = "second" }
    open.yield()
    await flushing.value
    #expect(session.status == "Couldn’t save progress.")
}

@MainActor @Test func reloadShowsDraftSyncedOutsideTheSession() throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let session = try DraftSession(request: fixture.request, store: fixture.store, sync: nil)
    session.update { $0.askBackDraft = "mine" }
    try fixture.store.edit(session.document) { $0.generalNote = "peer" }
    session.reload()
    #expect(session.document.generalNote == "peer" && session.document.askBackDraft == "mine")
}

@MainActor @Test(arguments: [5, 6, 7])
func sessionEditsCoalesceAndRecover(index: Int) async throws {
    let request = try mixedRequests()[index]
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let server = DraftServer([request])
    let clock = DraftClock()
    let sync = DraftSyncCoordinator(store: store, transport: server, sleep: clock.sleep)
    let updates = AsyncStream<DraftSyncUpdate>.makeStream()
    await sync.setUpdateHandler { updates.continuation.yield($0) }
    let session = try DraftSession(request: request, store: store, sync: sync)
    let answer: AnswerPayload = switch request.interaction {
    case .rank: try .rank(rankAnswer(request))
    case .rate: try .rate(rateAnswer(request))
    case .buildCheck: try .buildCheck(buildAnswer(request))
    default: throw InboxError.invalidMedia
    }
    let id = request.identity.requestId
    await server.rejectNext(id)
    session.update { $0.seed(answer, for: request) }
    let first = try await clock.timer()
    session.update { $0.generalNote = "final" }
    let last = try await clock.timer()
    first.finish()
    #expect(await server.puts.isEmpty)
    last.finish()
    #expect(try await updates.stream.nextValue().failed)
    #expect(session.status == nil)
    #expect(await server.puts == [session.document.synced])
    await session.flush()
    #expect(try await !updates.stream.nextValue().failed)
    #expect(await server.puts.count == 2)
    #expect(try store.localState(id, revision: request.revision.revision) == .none)
}
