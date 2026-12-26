import Foundation
@testable import MeatboxCore
import Testing

@Test func deliverySections() {
    let cases: [(InboxSection, [InboxStatus])] = [
        (.toAnswer, [.open, .update, .conflict]),
        (.answered, [.reply, .agent, .unknown, .unavailable, .pending, .correction, .question,
                     .confirmation, .waitingForMac, .received, .retired, .cancelled, .expired,
                     .replaced, .handled]),
        (.reference, [.reference]),
    ]
    #expect(cases.map(\.0) == InboxSection.allCases)
    for (section, statuses) in cases {
        for status in statuses {
            #expect(status.section == section)
        }
    }
}

@Test func localExpiryStartsTheHistoryWindow() throws {
    let source = try mixedRequests()[1]
    let expiry = try Timestamp("2026-09-03T15:00:00Z")
    let request = try altered(source, field: "revision", key: "expiresAt",
                              value: .string(expiry.stringValue))
    var cache = InboxCache()
    try cache.reset(snapshot([request]), account: source.authority.recipientId)
    let boundary = expiry.date.addingTimeInterval(30 * 86400)
    #expect(cache.nextInboxDeadline(now: expiry.date) == boundary)
    #expect(cache.nextInboxDeadline(now: boundary) == nil)
    for offset in [-1, 0, 1] {
        let now = boundary.addingTimeInterval(Double(offset))
        let projection = InboxOrdering.project(cache, freshness: .live, now: now)
        let recent = InboxOrdering.recentAnswered(projection, cache: cache, now: now)
        #expect(projection[.answered].first?.settledAt == expiry)
        #expect(recent.visible.count == (offset < 0 ? 1 : 0))
        #expect(recent.totalCount == 1)
    }
}

@MainActor @Test(arguments: [1, 25, 30])
func clearAndRestoreBufferedHistory(count: Int) async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try mixedRequests()[1]
    let owner = source.authority.recipientId
    let account = AccountDirectory(root: root, accountId: owner)
    let settled = try Timestamp("2099-05-02T10:00:00Z")
    let receipts = try (0 ..< count).map { index in
        try altered(source, field: "identity", key: "requestId", value: .string("r-\(index)"))
            .updating(.cancelled, updatedAt: settled)
    }
    let server = ReplayTransport(snapshot(receipts.reversed()), token: "a")
    let store = try InboxStore(engine: SyncEngine(account: account, transport: server))
    try await store.refresh()
    let recent = InboxOrdering.recentAnswered(store.projection, cache: store.cache)
    let sorted = receipts.map(\.identity.requestId.stringValue).sorted()
    #expect(recent.visible.map(\.id.stringValue) == Array(sorted.prefix(25)))
    #expect(recent.hiddenCount == max(0, count - 25))
    try await store.clearRecentHistory(recent.visible)
    #expect(InboxOrdering.recentAnswered(store.projection, cache: store.cache).visible.isEmpty)
    #expect(InboxOrdering.recentAnswered(store.projection, cache: store.cache).hiddenCount == count)
    #expect(store.cache.requests.count == count)
    let project = source.identity.projectId
    checkFilteredHistory(store, source: source, count: count)
    let other = try AccountDirectory(root: root, accountId: AccountId("other"))
    let empty = ReplayTransport(snapshot([]), account: other.accountId)
    let isolated = try SyncEngine(account: other, transport: empty)
    #expect(try await isolated.current().0.hiddenAnswered.isEmpty)
    let restarted = try InboxStore(engine: SyncEngine(account: account, transport: server))
    try await restarted.reload()
    #expect(restarted.canUndoClearRecentHistory)
    #expect(InboxOrdering.recentAnswered(restarted.projection, cache: restarted.cache).visible
        .isEmpty)
    await server.compact(snapshot(receipts, cursor: 2), pages: [])
    try await restarted.refresh()
    #expect(InboxOrdering.recentAnswered(restarted.projection, cache: restarted.cache).visible
        .isEmpty)
    try await store.engine.mute(project, muted: true)
    try await restarted.undoClearRecentHistory()
    #expect(restarted.cache.muted.contains(project))
    #expect(!restarted.canUndoClearRecentHistory)
    #expect(InboxOrdering.recentAnswered(restarted.projection, cache: restarted.cache).visible
        .map(\.id) == recent.visible.map(\.id))
    try await restarted.clearRecentHistory(recent.visible)
    try await checkHistoryScope(account, kept: receipts[0], hidden: restarted.cache.hiddenAnswered)
    try AccountSessionManager(root: root, credentials: InMemoryCredentialStore()).revoke(owner)
    #expect(!FileManager.default.fileExists(atPath: account.directory.path))
}

private func checkHistoryScope(
    _ account: AccountDirectory, kept: DecisionRequest, hidden: Set<SettledReceiptIdentity>
) async throws {
    let changed = ReplayTransport(snapshot([kept]), token: "b")
    let rescoped = try SyncEngine(account: account, transport: changed)
    try await rescoped.mute(kept.identity.projectId, muted: false)
    let before = try await rescoped.current().0
    #expect(before.hiddenAnswered == hidden)
    #expect(before.canUndoClearRecentHistory)
    try await rescoped.synchronize()
    let synced = try await rescoped.current().0
    let identity = SettledReceiptIdentity.terminal(
        requestId: kept.identity.requestId, status: .cancelled, settledAt: kept.revision.updatedAt
    )
    #expect(synced.hiddenAnswered == [identity])
    #expect(synced.lastClearedAnswered == [identity])
}

@Test func historyUsesSettlementThenReceiptTime() throws {
    let source = try mixedRequests()[1]
    let time = try Timestamp("2026-09-03T15:00:00Z")
    let earlier = try altered(source, field: "identity", key: "requestId", value: .string("a"))
        .updating(.cancelled, updatedAt: time)
    let later = try altered(source, field: "revision", key: "receivedAt",
                            value: .string("2026-09-02T15:00:00Z"))
        .updating(.cancelled, updatedAt: time)
    let expired = try altered(source, field: "identity", key: "requestId", value: .string("b"))
    let newest = try altered(expired, field: "revision", key: "expiresAt",
                             value: .string("2026-09-04T15:00:00Z"))
    let stale = try altered(source, field: "identity", key: "requestId", value: .string("c"))
        .updating(.cancelled, updatedAt: Timestamp("2026-08-01T15:00:00Z"))
    var cache = InboxCache()
    try cache.reset(snapshot([earlier, later, newest, stale]),
                    account: source.authority.recipientId)
    let now = time.date.addingTimeInterval(86400)
    let projection = InboxOrdering.project(cache, freshness: .live, now: now)
    let history = InboxOrdering.recentAnswered(projection, cache: cache, now: now)
    #expect(history.visible.map(\.id) == [newest, later, earlier].map(\.identity.requestId))
    let recent = history.visible.compactMap(\.settledIdentity)
    let expiredIdentity = try #require(projection[.answered]
        .first { $0.id == stale.identity.requestId }?
        .settledIdentity)
    cache.clearRecentHistory([recent[0]], now: now)
    cache.clearRecentHistory([expiredIdentity], now: now)
    #expect(cache.lastClearedAnswered == [recent[0]])
    cache.clearRecentHistory([expiredIdentity, recent[1]], now: now)
    #expect(cache.lastClearedAnswered == [recent[1]])
    #expect(cache.hiddenAnswered == Set(recent.prefix(2)))
    cache.clearRecentHistory(recent, now: now)
    cache.pruneHistory(now: now.addingTimeInterval(30 * 86400))
    #expect(cache.hiddenAnswered.isEmpty && !cache.canUndoClearRecentHistory)
}

@Test func correctedReceiptReappears() throws {
    let source = try mixedRequests()[1]
    let first = try answered(source, .respond("First"))
    let next = try answered(source, .respond("Corrected"))
    let record = try #require(next.recordedAnswer)
    let correction = try AnswerRecord(eventId: EventId("corrected"), answeredAt: record.answeredAt,
                                      submission: record.submission)
    let corrected = source.updating(.answered, outcome: .answered(correction))
    var cache = InboxCache()
    let now = first.revision.updatedAt.date
    for request in [first, corrected] {
        let event = try #require(request.recordedAnswer?.eventId)
        let delivery = DeliveryUpdate(eventId: event, delivery: .acknowledged)
        let state = SyncSnapshot(cursor: 1, configVersion: 1, projects: [],
                                 requests: [.supported(request)], deliveryStates: [delivery],
                                 drafts: [])
        try cache.reset(state, account: request.authority.recipientId)
        let projection = InboxOrdering.project(cache, freshness: .live, now: now)
        let recent = InboxOrdering.recentAnswered(projection, cache: cache, now: now)
        let identity = SettledReceiptIdentity.answered(requestId: request.identity.requestId,
                                                       eventId: event)
        #expect(recent.visible.first?.settledIdentity == identity)
        cache.pruneHistory(now: now)
        #expect(cache.hiddenAnswered.isEmpty)
        cache.clearRecentHistory([identity], now: now)
        #expect(InboxOrdering.recentAnswered(projection, cache: cache, now: now).visible.isEmpty)
        let submission = try #require(request.recordedAnswer?.submission)
        let pending = PendingSubmission(operation: .correct(
            AnswerCorrection(supersedesEventId: event, submission: submission)
        ))
        cache.journal = [pending]
        cache.pruneHistory(now: now)
        cache.reject(pending, code: "unsupported_schema", winner: nil)
        cache.pruneHistory(now: now)
        #expect(cache.hiddenAnswered == [identity] && cache.lastClearedAnswered == [identity])
    }
}

@Test func syncingAnswersStayAtTopOfRecentAnswered() throws {
    let source = try mixedRequests()[1]
    let old = try Timestamp("2026-07-01T10:00:00Z")
    let settled = try Timestamp("2026-09-03T15:00:00Z")
    let now = settled.date.addingTimeInterval(86400)
    let syncing = try altered(source, field: "identity", key: "requestId", value: .string("sync"))
        .updating(.open, updatedAt: old)
    let submission = try #require(answered(syncing, .respond("Queued")).recordedAnswer?.submission)
    let receipts = try (0 ..< 26).map { index in
        try altered(source, field: "identity", key: "requestId", value: .string("r-\(index)"))
            .updating(.cancelled, updatedAt: settled)
    }
    var cache = InboxCache()
    try cache.reset(snapshot([syncing] + receipts), account: source.authority.recipientId)
    cache.journal = [PendingSubmission(operation: .answer(submission))]
    let projection = InboxOrdering.project(cache, freshness: .live, now: now)
    let recent = InboxOrdering.recentAnswered(projection, cache: cache, now: now)
    #expect(recent.visible.count == 26)
    #expect(recent.visible.first?.id == syncing.identity.requestId)
    #expect(recent.visible.first?.status == .pending)
    #expect(recent.visible.first?.settledIdentity == nil)
    #expect(recent.hiddenCount == 1)
    cache.clearRecentHistory(recent.visible.compactMap(\.settledIdentity), now: now)
    let cleared = InboxOrdering.recentAnswered(projection, cache: cache, now: now)
    #expect(cleared.visible.map(\.id) == [syncing.identity.requestId])
    cache.undoClearRecentHistory()
    let restored = InboxOrdering.recentAnswered(projection, cache: cache, now: now)
    #expect(restored.visible.map(\.id) == recent.visible.map(\.id))
}

@MainActor private func checkFilteredHistory(
    _ store: InboxStore, source: DecisionRequest, count: Int
) {
    store.filter.section = .answered
    #expect(store.projection.rows.count == count)
    store.filter = InboxFilter()
    store.filter.search = source.presentation.question
    #expect(store.projection.rows.count == count)
    store.filter = InboxFilter()
    store.filter.project = source.identity.projectId
    #expect(store.projection.rows.count == count)
    store.filter = InboxFilter()
    store.filter.kind = InteractionKind(source.interaction)
    #expect(store.projection.rows.count == count)
}
