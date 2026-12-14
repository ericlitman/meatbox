import Foundation
@testable import MeatboxCore
import Testing

private actor ClarifyingTransport: InboxTransport {
    nonisolated let accountId: AccountId?
    private let request: DecisionRequest
    private let drops: Int
    private(set) var sends = 0

    init(_ request: DecisionRequest, drops: Int) {
        accountId = request.authority.recipientId
        self.request = request
        self.drops = drops
    }

    func snapshot() -> SyncSnapshot {
        MeatboxCoreTests.snapshot([request])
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
        guard case let .askBack(question, _, _) = pending.operation else {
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
                                 attachmentDigest: request.revision.contentDigest, note: "[]",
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
