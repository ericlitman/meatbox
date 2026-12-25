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
    SyncSnapshot(cursor: cursor, configVersion: 1, projects: [],
                 requests: requests.map(VersionedDecisionRequest.supported),
                 deliveryStates: [], drafts: [])
}

func unsupportedRequest() throws -> VersionedDecisionRequest {
    try fixture("compatibility-future.json", as: [FixtureRow].self)[0].request
}

actor ReplayTransport: InboxTransport {
    nonisolated let accountId: AccountId?
    nonisolated let tokenHash: String?
    private var initial: SyncSnapshot
    private var pages: [SyncPage] = []
    private var expired = false
    private var conflict: String?
    private var beforeChanges: (@Sendable () async throws -> Void)?
    private var beforeSubmit: (@Sendable () async throws -> Void)?
    private let drops: Int
    private(set) var cursors: [UInt64] = []
    private(set) var sends: [PendingSubmission] = []
    private(set) var snapshots = 0
    private(set) var configs = 0

    init(_ initial: SyncSnapshot, account: AccountId? = nil, drops: Int = 1, token: String? = nil) {
        self.drops = drops
        tokenHash = token
        if case let .supported(first)? = initial.requests.first {
            accountId = account ?? first.authority.recipientId
        } else {
            accountId = account
        }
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

    func onNextChanges(_ hook: @escaping @Sendable () async throws -> Void) {
        beforeChanges = hook
    }

    func onNextSubmit(_ hook: @escaping @Sendable () async throws -> Void) {
        beforeSubmit = hook
    }

    func snapshot() -> SyncSnapshot {
        snapshots += 1
        return initial
    }

    func config(etag _: String?) throws -> (config: InboxConfig, etag: String)? {
        configs += 1
        let config = try InboxConfig(
            accountId: #require(accountId),
            accountDisplayName: "Synthetic",
            publicUrl: #require(URL(string: "https://synthetic.invalid")),
            publicKeyEd25519: "",
            configVersion: 3,
            projects: [.string("refreshed")],
            aliases: [],
            bindings: [],
            showRealAfterPreviews: true
        )
        return (config, "synthetic")
    }

    func changes(cursor: UInt64) async throws -> SyncPage {
        if let hook = beforeChanges {
            beforeChanges = nil
            try await hook()
        }
        cursors.append(cursor)
        if expired {
            expired = false
            throw InboxError.cursorExpired
        }
        if !pages.isEmpty {
            return try JSONDecoder().decode(SyncPage.self,
                                            from: JSONEncoder().encode(pages.removeFirst()))
        }
        return SyncPage(cursor: cursor, hasMore: false, configVersion: 1, changes: [])
    }

    func submit(_ pending: PendingSubmission) async throws -> SubmissionReceipt {
        sends.append(pending)
        if let hook = beforeSubmit {
            beforeSubmit = nil
            try await hook()
        }
        if sends.count <= drops {
            throw URLError(.networkConnectionLost)
        }
        let match = initial.requests.lazy.compactMap { versioned -> DecisionRequest? in
            guard case let .supported(request) = versioned else { return nil }
            return request.identity.requestId == pending.requestId ? request : nil
        }.first
        guard let request = match else {
            throw ContractError.invalid("request")
        }
        if case let .askBack(question, _, _) = pending.operation {
            let event = try EventEnvelope(eventId: EventId("question"),
                                          ownerConsumerId: request.returnRoute.ownerConsumerId,
                                          conversationId: request.identity.conversationId,
                                          supersedesEventId: nil, delivery: .saved,
                                          payload: .clarificationQuestion(question))
            return SubmissionReceipt(status: "committed", replay: false, outcome: nil, event: event,
                                     currentRevision: question.baseRevision)
        }
        guard case let .answer(value) = pending.operation else {
            throw ContractError.invalid("answer")
        }
        let answer = try AnswerRecord(
            eventId: EventId("result"),
            answeredAt: request.revision.updatedAt,
            submission: value
        )
        if conflict == "not_found" {
            throw InboxError.rejected(404, "not_found")
        }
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
    try await checkAsyncProperty(Gen.int(in: 2 ... 10000), seed: 10, maxRuns: 24) { context, seed in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let row = requests[seed % requests.count]
        let base = UInt64(seed)
        let start = seed.isMultiple(of: 2) ? 1 : base + 1
        let account = AccountDirectory(root: root, accountId: row.authority.recipientId)
        let server = ReplayTransport(snapshot(requests, cursor: start))
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()
        let change = SyncChange(seq: base + 1, request: .supported(row), deliveryState: nil,
                                draft: nil)
        let terminal = SyncChange(seq: base + 2, request: .supported(row.updating(.cancelled)),
                                  deliveryState: nil, draft: nil)
        let future = try SyncChange(seq: base + 3, request: unsupportedRequest(),
                                    deliveryState: nil, draft: nil)
        let first = SyncPage(cursor: base + 2, hasMore: true, configVersion: 2,
                             changes: [terminal, change, terminal])
        let last = SyncPage(cursor: base + 3, hasMore: false, configVersion: 3,
                            changes: [change, future])
        await server.compact(snapshot([], cursor: base), pages: [first, last])
        try await engine.synchronize()
        let cache = try await engine.current().0
        let cursors = await server.cursors
        let count = await server.snapshots
        try context.assert(cursors == [start, start, base, base + 2] && count == 2)
        let revoked = row.identity.requestId.stringValue == "record"
        try context.assert(cache.cursor == base + 3 && cache.requests.count == (revoked ? 0 : 1))
        try context.assert(revoked
            || cache.requests[row.identity.requestId]?.revision.state == .cancelled)
        try context.assert(cache.unsupported["record"]?.schemaVersion == 2)
        let configs = await server.configs
        try context.assert(configs == 1 && cache.configVersion == 3)
        try context.assert(cache.projects == [.string("refreshed")])
    }
}

@Test func offlineReplay() async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    let dotted = try altered(request, field: "identity", key: "requestId", value: .string("."))
    let codes = ["committed", "already_answered", "stale_revision", "expired", "not_found"]
    try await checkAsyncProperty(Gen.int(in: 0 ... 9999), seed: 11, maxRuns: 32) { context, seed in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let server = ReplayTransport(snapshot([request, dotted]))
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()
        let actions = InboxActionController(engine: engine)
        let unsendable: Void? = try? await actions.answer(.respond("dot"), for: dotted)
        try context.assert(unsendable == nil)
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = "private \(seed)"
        try engine.drafts.edit(draft)
        if seed.isMultiple(of: 2) {
            try await actions.answer(.respond("send"), for: request)
        } else {
            await server.onNextChanges { try await actions.answer(.respond("send"), for: request) }
        }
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
        case "stale_revision", "not_found": .open
        default: .answered
        }
        try context.assert(cache.requests[id]?.revision.state == expected)
    }
}

@Test func missingCredentialIsReported() async throws {
    let request = try mixedRequests()[0]
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let transport = try HTTPInboxTransport(
        endpoint: #require(URL(string: "http://127.0.0.1:9")), account: account,
        publicKeyEd25519: Data(repeating: 9, count: 32).base64URL,
        credentials: InMemoryCredentialStore()
    )
    let engine = try SyncEngine(account: account, transport: transport)
    let attempt = Task { try await engine.synchronizeWithBackoff() }
    let watchdog = Task {
        try await Task.sleep(for: .seconds(3))
        attempt.cancel()
    }
    defer { watchdog.cancel() }
    do {
        try await attempt.value
        Issue.record("expected missing credential")
    } catch URLError.userAuthenticationRequired {}
}

func permissionRequest() throws -> DecisionRequest {
    let original = try mixedRequests()[3]
    guard case var .object(revision) = try JSONValue(encoding: original.revision) else {
        throw ContractError.invalid("revision")
    }
    revision["expiresAt"] = .string("2099-01-01T00:00:00Z")
    return try sealed(altered(original, field: "revision", value: .object(revision)))
}

@MainActor @Test func draftRejectionKeepsInboxLive() async throws {
    let request = try permissionRequest()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let sibling = try mixedRequests()[1]
    let server = DraftServer([request, sibling])
    let id = request.identity.requestId
    await server.rejectNext(id)
    let saved = DraftFileStore(account: account)
    for item in [request, sibling] {
        try saved.edit(DraftDocument(request: item, updatedAt: item.revision.updatedAt))
    }
    let engine = try SyncEngine(account: account, transport: server)
    let inbox = InboxStore(engine: engine)
    try await inbox.refresh()
    #expect(inbox.freshness == .live && inbox.failure == nil)
    #expect(inbox.draftNotices == [id: .unsynced])
    #expect(await server.puts.count == 2)
    #expect(try saved.localState(sibling.identity.requestId,
                                 revision: sibling.revision.revision) == .none)
    try await inbox.refresh()
    #expect(inbox.freshness == .live && inbox.failure == nil)
    #expect(inbox.draftNotices.isEmpty)
    #expect(await server.puts.map(\.requestId).filter { $0 == id }.count == 2)
    try await InboxActionController(engine: engine).confirmPermission(for: request,
                                                                      approveOnce: true)
    let state = try await engine.current().0.requests[request.identity.requestId]?.revision.state
    #expect(state == .answered)
}

@Test func futureSchemaDeltaRevokesWrites() async throws {
    let request = try altered(mixedRequests()[1], field: "identity", key: "requestId",
                              value: .string("record"))
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let server = ReplayTransport(snapshot([request]))
    let engine = try SyncEngine(account: account, transport: server)
    try await engine.synchronize()
    let future = try SyncChange(seq: 2, request: unsupportedRequest(), deliveryState: nil,
                                draft: nil)
    await server.compact(snapshot([request]), pages: [
        SyncPage(cursor: 2, hasMore: false, configVersion: 1, changes: [future]),
    ])
    try await engine.synchronize()
    let cache = try await engine.current().0
    #expect(cache.requests[request.identity.requestId] == nil)
    let write: Void? = try? await InboxActionController(engine: engine)
        .answer(.respond("late"), for: request)
    #expect(write == nil)
}

@Test func secondEngineKeepsQueuedAnswer() async throws {
    let request = try mixedRequests()[1]
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let server = ReplayTransport(snapshot([request]))
    let first = try SyncEngine(account: account, transport: server)
    try await first.synchronize()
    let second = try SyncEngine(account: account, transport: server)
    try await InboxActionController(engine: first).answer(.respond("queued"), for: request)
    try await second.mute(ProjectId("quiet"), muted: true)
    let saved = try await SyncEngine(account: account, transport: server).current().0
    #expect(saved.journal.count == 1 && saved.muted.count == 1)
}

@Test func trustFailureIsReported() async throws {
    let request = try mixedRequests()[0]
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let server = ReplayTransport(snapshot([request]))
    let engine = try SyncEngine(account: account, transport: server)
    try await engine.synchronize()
    await server.onNextChanges { throw URLError(.serverCertificateUntrusted) }
    do {
        try await engine.synchronizeWithBackoff()
        Issue.record("expected trust failure")
    } catch URLError.serverCertificateUntrusted {}
}

@Test func answerQueuedDuringConfirmationIsSent() async throws {
    let permission = try permissionRequest()
    let answerable = try mixedRequests()[1]
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: permission.authority.recipientId)
    let server = ReplayTransport(snapshot([permission, answerable]), drops: 0)
    let engine = try SyncEngine(account: account, transport: server)
    try await engine.synchronize()
    let (entered, signal) = AsyncStream<Void>.makeStream()
    await server.onNextSubmit {
        signal.yield()
        try await Task.sleep(for: .milliseconds(200))
        throw InboxError.conflict("expired", permission.revision.revision, nil)
    }
    let actions = InboxActionController(engine: engine)
    let confirmation = Task {
        try await actions.confirmPermission(for: permission, approveOnce: true)
    }
    for await _ in entered {
        break
    }
    try await actions.answer(.respond("queued"), for: answerable)
    try await engine.synchronize()
    let confirmed: Void? = try? await confirmation.value
    let sends = await server.sends
    let cache = try await engine.current().0
    #expect(confirmed == nil && sends.count == 2 && cache.journal.isEmpty)
}
