import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

func mixedRequests() throws -> [DecisionRequest] {
    try fixture("mixed-inbox.json", as: [FixtureRow].self).map {
        guard case let .supported(request) = $0.request else {
            throw ContractError.invalid("mixed request")
        }
        return request
    }
}

func testDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
}

func snapshot(_ requests: [DecisionRequest], cursor: UInt64 = 1) -> SyncSnapshot {
    SyncSnapshot(cursor: cursor, configVersion: 1, projects: [], requests: requests,
                 deliveryStates: [], drafts: [])
}

actor ReplayTransport: InboxTransport {
    nonisolated let accountId: AccountId?
    private var initial: SyncSnapshot
    private var pages: [SyncPage] = []
    private var expired = false
    private var conflict: String?
    private(set) var cursors: [UInt64] = []
    private(set) var sends: [PendingSubmission] = []
    private(set) var snapshots = 0

    init(_ initial: SyncSnapshot, account: AccountId? = nil) {
        accountId = account ?? initial.requests.first?.authority.recipientId
        self.initial = initial
    }

    func compact(_ replacement: SyncSnapshot, pages: [SyncPage]) {
        initial = replacement
        self.pages = pages
        expired = true
    }

    func reject(_ code: String, replacement: SyncSnapshot) {
        conflict = code
        initial = replacement
    }

    func snapshot() -> SyncSnapshot {
        snapshots += 1
        return initial
    }

    func changes(cursor: UInt64) throws -> SyncPage {
        cursors.append(cursor)
        if expired {
            expired = false
            throw InboxError.cursorExpired
        }
        if !pages.isEmpty {
            return pages.removeFirst()
        }
        return SyncPage(cursor: cursor, hasMore: false, configVersion: 1, changes: [])
    }

    func submit(_ pending: PendingSubmission) throws -> SubmissionReceipt {
        sends.append(pending)
        if sends.count == 1 {
            throw URLError(.networkConnectionLost)
        }
        guard case let .answer(value) = pending.operation else {
            throw ContractError.invalid("answer")
        }
        let request = initial.requests[0]
        let answer = try AnswerRecord(
            eventId: EventId("result"),
            answeredAt: request.revision.updatedAt,
            submission: value
        )
        if let conflict {
            let winner: TerminalOutcome? = conflict == "already_answered" ? .answered(answer) : nil
            throw InboxError.conflict(conflict, request.revision.revision, winner)
        }
        let event = EventEnvelope(eventId: answer.eventId,
                                  ownerConsumerId: request.returnRoute.ownerConsumerId,
                                  conversationId: request.identity.conversationId,
                                  supersedesEventId: nil, delivery: .saved,
                                  payload: .answer(answer))
        return SubmissionReceipt(status: "committed", replay: true, outcome: .answered(answer),
                                 event: event, currentRevision: value.baseRevision)
    }
}

@Test func cursorRecovery() async throws {
    let requests = try mixedRequests()
    try await checkPropertyAsync(Gen.int(in: 2 ... 10000), seed: 10, maxRuns: 24) { context, seed in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let row = requests[seed % requests.count]
        let base = UInt64(seed)
        let account = AccountDirectory(root: root, accountId: row.authority.recipientId)
        let server = ReplayTransport(snapshot(requests))
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()
        let change = SyncChange(seq: base + 1, request: row, deliveryState: nil, draft: nil)
        let terminal = SyncChange(seq: base + 2, request: row.updating(.cancelled),
                                  deliveryState: nil, draft: nil)
        let first = SyncPage(cursor: base + 2, hasMore: true, configVersion: 2,
                             changes: [terminal, change, terminal])
        let last = SyncPage(cursor: base + 3, hasMore: false, configVersion: 3, changes: [change])
        await server.compact(snapshot([], cursor: base), pages: [first, last])
        try await engine.synchronize()
        let cache = try await engine.current().0
        let cursors = await server.cursors
        let count = await server.snapshots
        try context.assert(cursors == [1, 1, base, base + 2] && count == 2)
        try context.assert(cache.cursor == base + 3 && cache.requests.count == 1)
        try context.assert(cache.requests[row.identity.requestId]?.revision.state == .cancelled)
    }
}

@Test func offlineReplay() async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    guard case var .object(revision) = try JSONValue(encoding: request.revision) else {
        throw ContractError.invalid("revision")
    }
    revision["revision"] = .number(2)
    let newer = try altered(request, field: "revision", value: .object(revision))
    let codes = ["committed", "already_answered", "stale_revision", "expired"]
    try await checkPropertyAsync(Gen.int(in: 0 ... 9999), seed: 11, maxRuns: 32) { context, seed in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let server = ReplayTransport(snapshot([request]))
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = "private \(seed)"
        try engine.drafts.edit(draft)
        try engine.drafts.flushNow()
        try await InboxActionController(engine: engine).answer(
            .respond("send \(seed)"),
            for: request
        )
        do {
            try await engine.synchronize()
            throw ContractError.invalid("expected rejection")
        } catch URLError.networkConnectionLost {}
        let code = codes[seed % codes.count]
        if code != "committed" {
            let active = code == "stale_revision" ? newer : request
            await server.reject(code, replacement: snapshot([active], cursor: 2))
        }
        let resumed = try SyncEngine(account: account, transport: server)
        try await resumed.synchronize()
        let cache = try await resumed.current().0
        let sends = await server.sends
        try context.assert(sends.count == 2 && sends[0] == sends[1] && cache.journal.isEmpty)
        let saved = try resumed.drafts.load(id, revision: 1)
        try context.assert(saved?.draft.generalNote == draft.generalNote)
        try context.assert(cache.conflicts[id] == (code == "committed" ? nil : code))
        let version: UInt32 = code == "stale_revision" ? 2 : 1
        try context.assert(cache.requests[id]?.revision.revision == version)
        let expected: RequestState = switch code {
        case "expired": .expired
        case "stale_revision": .open
        default: .answered
        }
        try context.assert(cache.requests[id]?.revision.state == expected)
    }
}
