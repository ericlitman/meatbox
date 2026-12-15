import Foundation
@testable import MeatboxCore
import Testing

private actor ClarifyingTransport: InboxTransport {
    nonisolated let accountId: AccountId?
    private let requests: [DecisionRequest]
    private let drops: Int
    private(set) var sends = 0

    init(_ request: DecisionRequest, drops: Int) {
        self.init([request], drops: drops)
    }

    init(_ requests: [DecisionRequest], drops: Int) {
        accountId = requests.first?.authority.recipientId
        self.requests = requests
        self.drops = drops
    }

    func snapshot() -> SyncSnapshot {
        MeatboxCoreTests.snapshot(requests)
    }

    func changes(cursor: UInt64) -> SyncPage {
        SyncPage(cursor: cursor, hasMore: false, configVersion: 1, changes: [])
    }

    func config(etag _: String?) -> (config: InboxConfig, etag: String)? {
        nil
    }

    func submit(_ pending: PendingSubmission) throws -> SubmissionReceipt {
        sends += 1
        if sends <= drops {
            throw URLError(.networkConnectionLost)
        }
        guard case let .askBack(question, _, _) = pending.operation,
              let request = requests.first(where: { $0.identity.requestId == question.requestId })
        else {
            throw ContractError.invalid("question")
        }
        let event = try EventEnvelope(eventId: EventId("question"),
                                      ownerConsumerId: request.returnRoute.ownerConsumerId,
                                      conversationId: request.identity.conversationId,
                                      supersedesEventId: nil, delivery: .saved,
                                      payload: .clarificationQuestion(question))
        return SubmissionReceipt(status: "committed", replay: false, outcome: nil, event: event,
                                 currentRevision: question.baseRevision)
    }
}

@Test func acceptedAskBackClearsOnlyTheSentQuestion() async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let owner = request.authority.recipientId
    let cases = [(0, false, true), (1, false, true), (0, true, true), (1, true, true),
                 (0, false, false), (1, false, false)]
    for (drops, retyped, drafted) in cases {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = ClarifyingTransport(request, drops: drops)
        var engine = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                                    transport: server)
        try await engine.synchronize()
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = "keep"
        draft.askBackDraft = "Which scale?"
        draft.items = [ItemDraft(itemId: DraftDocument.askBackAnchors,
                                 attachmentDigest: DraftDocument.askBackAnchorDigest, note: "[]",
                                 pins: [], viewport: nil, playheadMs: nil, ratingDraft: nil)]
        if drafted {
            try engine.drafts.edit(draft)
        }
        try await InboxActionController(engine: engine)
            .askBack(AskBackComposerModel(text: "Which scale?"), for: request)
        if retyped {
            try engine.drafts.edit(draft) { $0.askBackDraft = "Which unit?" }
        }
        if drops > 0 {
            await #expect(throws: URLError.self) { try await engine.synchronize() }
            engine.drafts.close()
            engine = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                                    transport: server)
        }
        try await engine.synchronize()
        let cache = try await engine.current().0
        #expect(cache.journal.isEmpty)
        #expect(cache.requests[id]?.revision.state == .waitingForReply)
        let saved = try engine.drafts.load(id, revision: request.revision.revision)
        guard drafted else {
            #expect(saved == nil)
            continue
        }
        let label = "drops \(drops) retyped \(retyped)"
        #expect(saved?.draft.generalNote == "keep", "\(label)")
        #expect(saved?.draft.askBackDraft == (retyped ? "Which unit?" : nil), "\(label)")
        let anchored = saved?.draft.items.contains { $0.itemId == DraftDocument.askBackAnchors }
        #expect(anchored == retyped, "\(label)")
    }
}

private func askable() throws -> [DecisionRequest] {
    try mixedRequests().filter {
        $0.revision.state == .open && ContractCompatibility.checkWriteSupport($0).isEmpty
            && $0.revision.expiresAt.map { $0.date > Date() } != false
    }
}

@Test func unreadableDraftDoesNotBlockAcceptedAskBack() async throws {
    let requests = try Array(askable().prefix(2))
    try #require(requests.count == 2)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: requests[0].authority.recipientId)
    let engine = try SyncEngine(account: account,
                                transport: ClarifyingTransport(requests, drops: 0))
    try await engine.synchronize()
    let corrupt = account.draft(requests[0].identity.requestId,
                                revision: requests[0].revision.revision)
    try FileManager.default.createDirectory(at: corrupt.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try Data("{".utf8).write(to: corrupt)
    for request in requests {
        try await InboxActionController(engine: engine)
            .askBack(AskBackComposerModel(text: "Which scale?"), for: request)
    }
    try await engine.synchronize()
    let cache = try await engine.current().0
    #expect(cache.journal.isEmpty)
    for request in requests {
        #expect(cache.requests[request.identity.requestId]?.revision.state == .waitingForReply)
    }
    #expect(try Data(contentsOf: corrupt) == Data("{".utf8))
}

@Test func changedAnchorsKeepNewerAskBackDraft() async throws {
    let candidates = try askable()
    let request = try #require(candidates.first)
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try SyncEngine(
        account: AccountDirectory(root: root, accountId: request.authority.recipientId),
        transport: ClarifyingTransport(request, drops: 0)
    )
    try await engine.synchronize()
    func anchored(_ ids: [AttachmentId]) throws -> ItemDraft {
        try ItemDraft(itemId: DraftDocument.askBackAnchors,
                      attachmentDigest: DraftDocument.askBackAnchorDigest,
                      note: JSONValue(encoding: ids).canonicalJSON(), pins: [], viewport: nil,
                      playheadMs: nil, ratingDraft: nil)
    }
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.askBackDraft = "Which scale?"
    draft.items = try [anchored([])]
    try engine.drafts.edit(draft)
    try await InboxActionController(engine: engine)
        .askBack(AskBackComposerModel(text: "Which scale?"), for: request)
    let shared = try [AttachmentId("shot")]
    try engine.drafts.edit(draft) { $0.items = try [anchored(shared)] }
    try await engine.synchronize()
    #expect(try await engine.current().0.journal.isEmpty)
    let saved = try engine.drafts.load(id, revision: request.revision.revision)
    #expect(saved?.draft.askBackDraft == "Which scale?")
    #expect(try saved?.draft.askBackAnchorIds == shared)
}

@Test func persistedSettlementClearsAcceptedDraftLater() async throws {
    let requests = try Array(askable().prefix(2))
    try #require(requests.count == 2)
    let owner = requests[0].authority.recipientId
    for reopen in [true, false] {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = ClarifyingTransport(requests, drops: 0)
        var engine = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                                    transport: server)
        try await engine.synchronize()
        var saved: [(URL, Data)] = []
        for (request, text) in zip(requests, ["Which scale?", "Which unit?"]) {
            var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
            draft.askBackDraft = text
            draft.items = [ItemDraft(itemId: DraftDocument.askBackAnchors,
                                     attachmentDigest: DraftDocument.askBackAnchorDigest,
                                     note: "[]", pins: [], viewport: nil, playheadMs: nil,
                                     ratingDraft: nil)]
            try engine.drafts.edit(draft)
            let file = engine.drafts.account.draft(request.identity.requestId,
                                                   revision: request.revision.revision)
            try saved.append((file, Data(contentsOf: file)))
            try Data("{".utf8).write(to: file)
            try await InboxActionController(engine: engine)
                .askBack(AskBackComposerModel(text: "Which scale?"), for: request)
        }
        try await engine.synchronize()
        let accepted = try await engine.current().0
        #expect(accepted.journal.isEmpty)
        #expect(accepted.pendingAskBackSettlements.count == 2)
        for (file, data) in saved {
            try data.write(to: file)
        }
        if reopen {
            engine.drafts.close()
            engine = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                                    transport: server)
        } else {
            try await engine.synchronize()
        }
        #expect(try await engine.current().0.pendingAskBackSettlements.isEmpty, "\(reopen)")
        let drafts = try requests.map {
            try engine.drafts.load($0.identity.requestId, revision: $0.revision.revision)
        }
        #expect(drafts[0]?.draft.askBackDraft == nil, "reopen \(reopen)")
        #expect(drafts[1]?.draft.askBackDraft == "Which unit?", "reopen \(reopen)")
    }
}

@Test func settlingClarificationKeepsProgressNamedLikeAnchors() throws {
    let request = try #require(mixedRequests().first)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let ranking = ItemDraft(itemId: DraftDocument.askBackAnchors,
                            attachmentDigest: ContentDigest(hashing: "ranked set"), note: nil,
                            pins: [], viewport: nil, playheadMs: MediaCount(milliseconds: 4000),
                            ratingDraft: #"{"picks":["a"]}"#)
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.askBackDraft = "Which scale?"
    draft.items = [ranking]
    try store.edit(draft)
    try store.settle(ClarificationQuestion(requestId: request.identity.requestId,
                                           baseRevision: request.revision.revision,
                                           text: "Which scale?"), anchors: [])
    let saved = try store.load(request.identity.requestId, revision: request.revision.revision)
    #expect(saved?.draft.askBackDraft == nil)
    #expect(saved?.draft.items == [ranking])
}

@Test func clarificationReceiptSeparatesLocalAndSharedQuestions() throws {
    let request = try mixedRequests()[1]
    let question = ClarificationQuestion(requestId: request.identity.requestId,
                                         baseRevision: request.revision.revision,
                                         text: "What is the deadline?")
    let pending = try PendingSubmission(operation: .askBack(question, [], IdempotencyKey("ask")))
    var cache = InboxCache()
    cache.journal = [pending]
    let queued = RequestDetailPresentation(request, cache: cache)
    #expect(queued.status == .question && queued.localFacts == [question.text])
    #expect(queued.history.isEmpty && cache.journal == [pending])
    let waiting = request.updating(.waitingForReply, question: question)
    cache.journal = []
    let shared = RequestDetailPresentation(waiting, cache: cache)
    #expect(shared.heading == "Your question" && shared.localFacts.isEmpty)
    #expect(shared.facts == [question.text] && shared.history.first?.question == question)
    #expect(!shared.canChange)
}
