import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

func altered(
    _ request: DecisionRequest,
    field: String,
    value: JSONValue
) throws -> DecisionRequest {
    guard case var .object(raw) = try JSONValue(encoding: request) else {
        throw ContractError.invalid("request")
    }
    raw[field] = value
    return try JSONDecoder().decode(DecisionRequest.self, from: JSONEncoder().encode(raw))
}

func altered(
    _ request: DecisionRequest,
    field: String,
    key: String,
    value: JSONValue
) throws -> DecisionRequest {
    guard case var .object(fields)? = try JSONValue(encoding: request)[field] else {
        throw ContractError.invalid(field)
    }
    fields[key] = value
    return try altered(request, field: field, value: .object(fields))
}

private func labelled(_ request: DecisionRequest, label: String) throws -> DecisionRequest {
    guard case var .object(evidence) = try JSONValue(encoding: request.evidence),
          case var .array(items) = evidence["attachments"], case var .object(first) = items[0]
    else { throw ContractError.invalid("attachment") }
    first["label"] = .string(label)
    items[0] = .object(first)
    evidence["attachments"] = .array(items)
    return try altered(request, field: "evidence", value: .object(evidence))
}

@Test func mixedInboxOrdering() throws {
    let requests = try mixedRequests()
    let now = try Timestamp("2026-06-10T12:00:00Z").date
    let account = requests[0].authority.recipientId
    try checkProperty(Gen.int(in: 0 ... 9999), seed: 15) { context, seed in
        let index = seed % requests.count
        var rows = requests
        rows[0] = rows[0].updating(.waitingForReply)
        rows[1] = rows[1].updating(.handledElsewhere)
        let muted = rows[index].identity.projectId
        var cache = InboxCache()
        cache.muted = [muted]
        try cache.reset(snapshot(rows), account: account)
        let original = InboxOrdering.project(cache, freshness: .live, now: now)
        let count = rows.filter { $0.revision.state == .open && $0.identity.projectId != muted }
            .count
        try context.assert(original.globalActionableCount == .live(count))
        try context.assert(original[.waiting].map(\.status) == [.reply])
        try context.assert(original[.answered].map(\.status) == [.handled])
        rows.swapAt(index, seed / rows.count % rows.count)
        try cache.reset(snapshot(rows), account: account)
        let reordered = InboxOrdering.project(cache, freshness: .live, now: now)
        try context.assert(original == reordered)
        var filter = InboxFilter()
        filter.project = rows[index].identity.projectId
        filter.kind = InteractionKind(rows[index].interaction)
        let filtered = InboxOrdering.project(cache, freshness: .stale, filter: filter, now: now)
        try context.assert(filtered.rows.map(\.id) == [rows[index].identity.requestId])
        try context.assert(filtered.globalActionableCount == .stale(lastKnown: count))
        var buffer = HitTargetStabilityBuffer()
        buffer.update(original.rows, holding: false)
        buffer.update(filtered.rows, holding: true)
        try context.assert(buffer.rows == original.rows && buffer.updateCount == rows.count - 1)
        buffer.applyUpdates()
        try context.assert(buffer.rows == filtered.rows)
    }
}

@Test func blindedSearchAndAskBack() async throws {
    let requests = try mixedRequests()
    try await checkPropertyAsync(Gen.int(in: 1 ... 9999), seed: 16, maxRuns: 16) { context, seed in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let label = "unreleased-\(seed)"
        let hidden = try labelled(requests[6], label: label)
        let visible = try labelled(requests[2], label: label)
        let account = AccountDirectory(root: root, accountId: hidden.authority.recipientId)
        let server = ReplayTransport(snapshot([hidden, visible]))
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()
        var privateDraft = DraftDocument(request: hidden, updatedAt: hidden.revision.updatedAt)
        privateDraft.generalNote = label
        try engine.drafts.edit(privateDraft)
        try engine.drafts.receive(RemoteDraft(draftVersion: 1, draft: privateDraft,
                                              conflictBranches: []))
        let unsynced = try await MainActor.run {
            let inbox = InboxStore(engine: engine)
            let surface = UUID()
            inbox.editHere(hidden.identity.requestId, surface: surface)
            try inbox.edit(privateDraft, viewport: DraftViewport(), surface: surface)
            return inbox.unsynced
        }
        try context.assert(unsynced.isEmpty)
        let actions = InboxActionController(engine: engine)
        let question = AskBackComposerModel(text: "Which scale?")
        try await actions.askBack(question, for: hidden)
        let cache = try await engine.current().0
        let data = try cache.journal[0].body()
        try context.assert(data.range(of: Data(label.utf8)) == nil)
        var filter = InboxFilter()
        filter.search = label.uppercased()
        let projection = InboxOrdering.project(cache, freshness: .live, filter: filter)
        try context.assert(projection.rows.map(\.id) == [visible.identity.requestId])
        let anchors = hidden.evidence.attachments.map(\.id)
        let preview = try? AskBackComposerModel(text: "?", anchors: anchors).preview(for: hidden)
        try context.assert(preview == nil)
    }
}

@Test func offlineGrantSafety() async throws {
    let original = try mixedRequests()[3]
    try await checkPropertyAsync(Gen.int(in: 1 ... 9999), seed: 17, maxRuns: 12) { context, seed in
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        guard case var .object(revision) = try JSONValue(encoding: original.revision) else {
            throw ContractError.invalid("revision")
        }
        revision["expiresAt"] = .string("2099-01-01T00:00:00Z")
        let request = try altered(original, field: "revision", value: .object(revision))
        let server = ReplayTransport(snapshot([request]))
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let engine = try SyncEngine(account: account, transport: server)
        try await engine.synchronize()
        let actions = InboxActionController(engine: engine)
        do {
            try await actions.answer(
                .permission(PermissionAnswer(decision: .decline)),
                for: request
            )
            throw ContractError.invalid("expected rejection")
        } catch InboxError.invalidAction {}
        do {
            try await actions.confirmPermission(for: request, approveOnce: seed.isMultiple(of: 2))
            throw ContractError.invalid("expected rejection")
        } catch URLError.networkConnectionLost {}
        let restarted = try SyncEngine(account: account, transport: server)
        try await restarted.synchronize()
        let sends = await server.sends
        let cache = try await restarted.current().0
        try context.assert(sends.count == 1 && cache.journal.isEmpty)
        try context.assert(cache.conflicts[request.identity.requestId] == "confirmation_required")
        await server.reject("stale_revision", replacement: snapshot([request], cursor: 2))
        let live = InboxActionController(engine: restarted)
        do {
            try await live.confirmPermission(for: request, approveOnce: true)
            throw ContractError.invalid("expected rejection")
        } catch InboxError.conflict {}
        let freshness = try await restarted.current().1
        try context.assert(freshness != .live)
    }
}

@Test func queuedAnswerToFutureSchemaIsNotSent() async throws {
    let request = try altered(mixedRequests()[1], field: "identity", key: "requestId",
                              value: .string("record"))
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let server = ReplayTransport(snapshot([request]), drops: 0)
    let engine = try SyncEngine(account: account, transport: server)
    try await engine.synchronize()
    let future = try SyncChange(seq: 2, request: unsupportedRequest(), deliveryState: nil,
                                draft: nil)
    await server.compact(snapshot([request]), pages: [
        SyncPage(cursor: 2, hasMore: false, configVersion: 1, changes: [future]),
    ])
    let actions = InboxActionController(engine: engine)
    await server.onNextChanges { try await actions.answer(.respond("late"), for: request) }
    try await engine.synchronize()
    let cache = try await engine.current().0
    let sends = await server.sends
    #expect(sends.isEmpty && cache.journal.isEmpty && cache.cursor == 2)
    #expect(cache.conflicts[request.identity.requestId] == "unsupported_schema")
}

@Test func oneSectionPerRequestAndOneGlobalCount() throws {
    let all = try mixedRequests()
    let rows = [all[0], all[1].updating(.waitingForReply), all[2].updating(.reference),
                all[3].updating(.cancelled), all[4].updating(.staged)]
    var cache = InboxCache()
    try cache.reset(snapshot(rows), account: rows[0].authority.recipientId)
    let sections = InboxSection.allCases
    #expect(sections.map(\.rawValue) == ["To answer", "Waiting", "Answered", "Reference"])
    let expected = [[rows[0]], [rows[1]], [rows[3]], [rows[2]]]
    for (section, requests) in zip(sections, expected) {
        var filter = InboxFilter()
        filter.section = section
        let result = InboxOrdering.project(cache, freshness: .live, filter: filter)
        #expect(result.rows.map(\.id) == requests.map(\.identity.requestId))
        #expect(result.globalActionableCount == .live(1))
    }
    cache.snoozed[rows[0].identity.requestId] = .distantFuture
    #expect(InboxOrdering.project(cache, freshness: .live).globalActionableCount == .live(0))
    #expect(InboxOrdering.project(cache, freshness: .stale)
        .globalActionableCount == .stale(lastKnown: 0))
    let unknown = InboxOrdering.project(cache, freshness: .unavailable)
    #expect(unknown.globalActionableCount == .unknownUnavailable)
    #expect(unknown.rows.count == 4)
    #expect(unknown[.toAnswer].first?.snoozed == true)
}

@Test func currentEventAloneDeterminesDelivery() throws {
    let request = try answered(mixedRequests()[1], .respond("The ultramarine version"))
    let record = try #require(request.recordedAnswer)
    let cases: [(DeliveryState?, InboxStatus)] = [
        (nil, .unknown), (.saved, .agent), (.transportAccepted, .agent),
        (.acknowledged, .received), (.retired, .retired),
    ]
    for (delivery, expected) in cases {
        var updates = try [DeliveryUpdate(eventId: EventId("superseded"), delivery: .acknowledged)]
        if let delivery {
            updates.append(DeliveryUpdate(eventId: record.eventId, delivery: delivery))
        }
        var cache = InboxCache()
        let state = SyncSnapshot(cursor: 1, configVersion: 1, projects: [],
                                 requests: [.supported(request)], deliveryStates: updates,
                                 drafts: [])
        try cache.reset(state, account: request.authority.recipientId)
        var filter = InboxFilter()
        filter.search = "ULTRAMARINE"
        let result = InboxOrdering.project(cache, freshness: .live, filter: filter)
        #expect(result.rows.map(\.status) == [expected])
        #expect(result.globalActionableCount == .live(0))
        #expect(RequestDetailPresentation(request, cache: cache).delivery == expected)
    }
}

@Test func unsupportedAndConflictedRequestsRemainDiscoverable() throws {
    let open = try mixedRequests()[1]
    let newer = try altered(open, field: "requiredFeatures", value: .array([.string("future")]))
    var cache = InboxCache()
    try cache.reset(snapshot([newer]), account: open.authority.recipientId)
    let update = InboxOrdering.project(cache, freshness: .live)
    #expect(update[.toAnswer].first?.status == .update)
    #expect(update.globalActionableCount == .live(0))
    try cache.reset(snapshot([open]), account: open.authority.recipientId)
    cache.conflicts[open.identity.requestId] = "stale_revision"
    let result = InboxOrdering.project(cache, freshness: .live, unsynced: [open.identity.requestId])
    #expect(result[.toAnswer].first?.status == .conflict)
    guard case let .unsupported(envelope) = try unsupportedRequest() else {
        throw InboxError.invalidMedia
    }
    for section in InboxSection.allCases {
        var filter = InboxFilter()
        filter.section = section
        #expect(filter.includes(envelope) == (section == .reference))
    }
}

private func inode(of url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
}

@MainActor @Test func summaryCacheStorageRecoveryAndRevocation() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try AccountId("synthetic")
    let account = AccountDirectory(root: root, accountId: id)
    let (reqA, reqB, reqC) = try (RequestId("req-a"), RequestId("req-b"), RequestId("req-c"))
    let (keyA, keyB, keyC) = (Data([1, 2, 3]), Data([4, 5, 6]), Data([7, 8, 9]))
    let (one, two) = (CachedSummary(key: keyA, text: "One"), CachedSummary(key: keyB, text: "Two"))

    #expect(account.loadSummaries().isEmpty)
    account.pruneSummaries(keeping: [])
    #expect(!FileManager.default.fileExists(atPath: account.summariesFile.path))

    try FileManager.default.createDirectory(at: account.directory,
                                            withIntermediateDirectories: true)
    try Data("not-json".utf8).write(to: account.summariesFile, options: .atomic)
    #expect(account.loadSummaries().isEmpty)
    account.pruneSummaries(keeping: [reqA])

    account.saveSummary(one, for: reqA)
    #expect(account.loadSummaries() == [reqA.stringValue: one])
    let savedNode = try inode(of: account.summariesFile)
    account.saveSummary(one, for: reqA)
    #expect(try savedNode != nil && inode(of: account.summariesFile) == savedNode)

    let (first, duplicate) = (CachedSummary(key: keyA, text: "First"),
                              CachedSummary(key: keyA, text: "Second"))
    try account.write([
        reqA.stringValue: first,
        reqB.stringValue: duplicate,
        reqC.stringValue: CachedSummary(key: keyC, text: "  \n\t "),
    ], to: account.summariesFile)
    #expect(account.loadSummaries() == [reqA.stringValue: first, reqB.stringValue: duplicate])

    try account.write([String: CachedSummary](), to: account.summariesFile)
    let emptyNode = try inode(of: account.summariesFile)
    account.pruneSummaries(keeping: [])
    #expect(try emptyNode != nil && inode(of: account.summariesFile) == emptyNode)

    account.saveSummary(one, for: reqA)
    account.saveSummary(two, for: reqB)
    let beforeNoOp = try inode(of: account.summariesFile)
    account.pruneSummaries(keeping: [reqA, reqB])
    #expect(try beforeNoOp != nil && inode(of: account.summariesFile) == beforeNoOp)
    account.pruneSummaries(keeping: [reqA])
    #expect(account.loadSummaries() == [reqA.stringValue: one])

    try AccountSessionManager(root: root, credentials: InMemoryCredentialStore()).revoke(id)
    #expect(!FileManager.default.fileExists(atPath: account.directory.path))
    account.saveSummary(two, for: reqA)
    #expect(!FileManager.default.fileExists(atPath: account.directory.path))
    #expect(account.loadSummaries().isEmpty)
}

@MainActor @Test func summaryCacheSavesOnlyRowsCurrentInTheEngine() async throws {
    let open = try mixedRequests().filter { $0.revision.state == .open }
    let (first, second, stale) = try (open[0], open[1], RequestId("stale-request"))
    let (firstId, secondId) = (first.identity.requestId, second.identity.requestId)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: first.authority.recipientId)
    let transport = ReplayTransport(snapshot([first, second]), drops: 0, token: "a")
    let engine = try SyncEngine(account: account, transport: transport)
    let store = InboxStore(engine: engine)
    try await store.refresh()

    let one = CachedSummary(key: Data([10, 11]), text: "Summary one")
    let two = CachedSummary(key: Data([20, 21]), text: "Summary two")
    let both = [firstId.stringValue: one, secondId.stringValue: two]
    let any: @Sendable (PendingDecisionSummary, DecisionRequest) -> Bool = { _, _ in true }
    #expect(await !engine.saveSummary(one, for: firstId) { _, _ in false })
    #expect(await engine.saveSummary(one, for: firstId, matching: any))
    #expect(await engine.saveSummary(two, for: secondId, matching: any))
    #expect(await !engine.saveSummary(one, for: stale, matching: any))
    account.saveSummary(CachedSummary(key: Data([30, 31]), text: "Stale summary"), for: stale)

    store.filter.search = "unmatched-filter-query"
    #expect(store.projection[.toAnswer].isEmpty)
    try await store.refresh()
    #expect(account.loadSummaries() == both)

    await transport.compact(snapshot([first], cursor: 2), pages: [])
    try await engine.synchronize()
    #expect(await !engine.saveSummary(two, for: secondId, matching: any))
    #expect(account.loadSummaries() == [firstId.stringValue: one])
    await transport.compact(snapshot([first, second], cursor: 3), pages: [])
    try await engine.synchronize()
    #expect(await engine.saveSummary(two, for: secondId, matching: any))
    #expect(account.loadSummaries() == both)
    engine.drafts.close()
    #expect(await !engine.saveSummary(two, for: secondId, matching: any))
}

@MainActor @Test func summaryCacheRescopeAndPersistenceFlag() async throws {
    let first = try #require(mixedRequests().first { $0.revision.state == .open })
    let owner = first.authority.recipientId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: owner)
    let engine = try SyncEngine(account: account,
                                transport: ReplayTransport(snapshot([first]), token: "a"))
    try await engine.synchronize()
    let one = CachedSummary(key: Data([1]), text: "One")
    account.saveSummary(one, for: first.identity.requestId)
    engine.drafts.close()

    let offline = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                                 transport: ReplayTransport(snapshot([first]), token: "a"))
    let offlineStore = InboxStore(engine: offline)
    #expect(offlineStore.persistSummaries)
    #expect(offlineStore.savedSummaries == [first.identity.requestId.stringValue: one])
    let memoryOnly = InboxStore(engine: offline, persistSummaries: false)
    #expect(!memoryOnly.persistSummaries && memoryOnly.savedSummaries.isEmpty)
    offline.drafts.close()

    let inbox = account.directory.appending(component: "inbox.json")
    let scopedHash = try #require(account.load(InboxCache.self, at: inbox)?.tokenHash)
    let locked = account.summariesFile.appending(component: "locked")
    try FileManager.default.removeItem(at: account.summariesFile)
    try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
    try Data().write(to: locked.appending(component: "entry"))
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
    #expect(throws: (any Error).self) {
        try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                       transport: ReplayTransport(snapshot([first]), token: "b"))
    }
    #expect(try account.load(InboxCache.self, at: inbox)?.tokenHash == scopedHash)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)

    let rescoped = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                                  transport: ReplayTransport(snapshot([first]), token: "b"))
    #expect(InboxStore(engine: rescoped).savedSummaries.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: account.summariesFile.path))
    rescoped.drafts.close()
}
