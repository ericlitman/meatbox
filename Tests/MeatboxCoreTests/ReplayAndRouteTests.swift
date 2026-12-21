import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

private actor StagingServer: InboxTransport, ScreenshotTransport {
    nonisolated let accountId: AccountId?
    private let initial: SyncSnapshot
    private(set) var staged: [ContentDigest] = []
    private var failures: [URLError]

    init(_ request: DecisionRequest, failures: [URLError] = []) {
        accountId = request.authority.recipientId
        initial = MeatboxCoreTests.snapshot([request])
        self.failures = failures
    }

    func snapshot() -> SyncSnapshot {
        initial
    }

    func changes(cursor: UInt64) -> SyncPage {
        SyncPage(cursor: cursor, hasMore: false, configVersion: 1, changes: [])
    }

    func config(etag _: String?) -> (config: InboxConfig, etag: String)? {
        nil
    }

    func uploadScreenshot(
        _ digest: ContentDigest, project _: ProjectId, from store: DraftFileStore
    ) throws -> AttachmentId {
        if !failures.isEmpty {
            throw failures.removeFirst()
        }
        _ = try store.screenshot(digest)
        staged.append(digest)
        return try AttachmentId(digest.stringValue)
    }

    func submit(_ pending: PendingSubmission) throws -> SubmissionReceipt {
        guard case let .answer(value) = pending.operation,
              pending.screenshots.allSatisfy(staged.contains),
              case let .supported(request)? = initial.requests.first
        else { throw InboxError.rejected(422, "missing_blob") }
        let answer = try AnswerRecord(eventId: EventId("staged"),
                                      answeredAt: request.revision.updatedAt, submission: value)
        let event = EventEnvelope(eventId: answer.eventId,
                                  ownerConsumerId: request.returnRoute.ownerConsumerId,
                                  conversationId: request.identity.conversationId,
                                  supersedesEventId: nil, delivery: .saved,
                                  payload: .answer(answer))
        return SubmissionReceipt(status: "committed", replay: false, outcome: .answered(answer),
                                 event: event, currentRevision: value.baseRevision)
    }
}

private func queueBuildCheck(
    on server: StagingServer, request: DecisionRequest, root: URL
) async throws -> (SyncEngine, ContentDigest) {
    guard case let .buildCheck(spec) = request.interaction else { throw InboxError.invalidMedia }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let engine = try SyncEngine(account: account, transport: server)
    try await engine.synchronize()
    let shot = try engine.drafts.saveScreenshot(Data("\u{89}PNG retained".utf8))
    var check = DeviceCheckEngine(spec: spec, document: DraftDocument(
        request: request, updatedAt: request.revision.updatedAt
    ))
    check.observe("12.4")
    for item in spec.checks {
        check.mark(item.id, .pass, on: "12.4")
    }
    let first = try #require(spec.checks.first).id
    check.screenshot(shot, for: first, on: "12.4")
    try check.uploaded(AttachmentId(shot.digest.stringValue), digest: shot.digest,
                       build: "12.4", check: first)
    let answer = try #require(check.answer(.approved))
    try await InboxActionController(engine: engine).answer(.buildCheck(answer), for: request)
    return (engine, shot.digest)
}

private func buildCheckRequest() throws -> DecisionRequest {
    try altered(mixedRequests()[7], field: "revision", key: "expiresAt",
                value: .string("2099-01-01T00:00:00Z"))
}

@Test func queuedBuildCheckRestagesItsScreenshotBeforeReplay() async throws {
    let request = try buildCheckRequest()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = StagingServer(request)
    let (engine, shot) = try await queueBuildCheck(on: server, request: request, root: root)
    try await engine.synchronize()
    let cache = try await engine.current().0
    #expect(await server.staged == [shot])
    #expect(cache.journal.isEmpty)
    #expect(cache.conflicts[request.identity.requestId] == nil)
    #expect(cache.requests[request.identity.requestId]?.revision.state == .answered)
}

@Test func transientRestageFailureKeepsTheAnswerQueued() async throws {
    let request = try buildCheckRequest()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = StagingServer(request, failures: [URLError(.timedOut)])
    let (engine, shot) = try await queueBuildCheck(on: server, request: request, root: root)
    await #expect(throws: URLError.self) { try await engine.synchronize() }
    let queued = try await engine.current().0
    #expect(queued.journal.count == 1)
    #expect(queued.conflicts[request.identity.requestId] == nil)
    try await engine.synchronize()
    #expect(await server.staged == [shot])
    #expect(try await engine.current().0.journal.isEmpty)
}

@Test func receiptRouteRejectsAStillEditableRequest() throws {
    let open = try mixedRequests()[1]
    let id = open.identity.requestId
    let submission = try AnswerSubmission(requestId: id, baseRevision: open.revision.revision,
                                          idempotencyKey: IdempotencyKey("recorded"),
                                          answer: .respond("Done"))
    let record = try AnswerRecord(eventId: EventId("recorded"),
                                  answeredAt: open.revision.updatedAt, submission: submission)
    let answered = open.updating(.answered, outcome: .answered(record))
    var stale = InboxCache()
    try stale.reset(snapshot([open]), account: open.authority.recipientId)
    var current = InboxCache()
    try current.reset(snapshot([answered]), account: open.authority.recipientId)
    let route = NotificationRoute.receipt(id, revision: open.revision.revision, state: .answered)
    #expect(route.confirmed(by: stale) == .unavailable(.refreshFailed))
    #expect(route.confirmed(by: InboxCache()) == .unavailable(.refreshFailed))
    #expect(route.confirmed(by: current) == route)
}

@Test func notificationRouteNeedsTheVerifiedRevision() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    var cache = InboxCache()
    try cache.reset(snapshot([request]), account: request.authority.recipientId)
    let current = NotificationRoute.review(id, revision: request.revision.revision)
    let newer = NotificationRoute.review(id, revision: request.revision.revision + 1)
    #expect(current.confirmed(by: cache) == current)
    #expect(newer.confirmed(by: cache) == .unavailable(.refreshFailed))
    #expect(newer.confirmed(by: InboxCache()) == .unavailable(.refreshFailed))
}

@Test func imageSamplesRenderAsStillImages() throws {
    func sample(_ type: String) throws -> Sample {
        let digest = try ContentDigest("sha256:" + String(repeating: "ef", count: 32))
        return try Sample(attachmentId: AttachmentId("sample"),
                          media: PresentMedia(digest: digest,
                                              byteSize: MediaCount(milliseconds: 1)),
                          mediaType: type, peaks: nil, transcript: nil, blind: true)
    }
    #expect(try sample("image/png").presentation == .image)
    #expect(try sample("Text/Plain; charset=utf-8").presentation == .text)
    #expect(try sample("audio/wav").presentation == .playback)
    #expect(try sample("video/mp4").presentation == .playback)
}

func desktopBriefRequest(_ html: Data) throws -> DecisionRequest {
    let digest = "sha256:" + SHA256.hash(data: html).hex
    let brief: JSONValue = .object([
        "id": .string("brief"), "mediaType": .string("text/html"),
        "accessibleDescription": .string("Synthetic report"), "blindSafe": .bool(true),
        "availability": .object([
            "kind": .string("present"), "digest": .string(digest),
            "byteSize": .number(Decimal(html.count)),
        ]),
        "webBrief": .object([
            "allowedFocusIds": .array([]), "desktopPreferred": .bool(true),
            "minimumWidthPt": .number(640),
        ]),
    ])
    return try altered(mixedRequests()[0], field: "evidence", key: "attachments",
                       value: .array([brief]))
}

@Test func webBriefChecksDeclaredAndStoredSizes() throws {
    let limit = WebBriefPolicy.mobileByteLimit
    #expect(limit == 8 << 20)
    let html = Data(repeating: 0x20, count: Int(limit))
    let request = try desktopBriefRequest(html)
    let root = testDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try AttachmentId("brief")
    let file = root.appending(component: "brief.html")
    try html.write(to: file)
    #expect(try WebBriefPolicy(request: request, attachmentId: id, file: file,
                               byteLimit: limit).html == html)
    let grown = root.appending(component: "grown.html")
    let oversized = html + Data([0x20])
    try oversized.write(to: grown)
    #expect(throws: WebBriefPolicy.Failure.tooLarge) {
        try WebBriefPolicy(request: request, attachmentId: id, file: grown, byteLimit: limit)
    }
    let declared = try desktopBriefRequest(oversized)
    #expect(throws: WebBriefPolicy.Failure.tooLarge) {
        try WebBriefPolicy(request: declared, attachmentId: id, file: file, byteLimit: limit)
    }
}

@Test func notificationKeepsHistoricalReceiptsAndVerifiesReplacement() async throws {
    let source = try mixedRequests()[1].updating(.superseded)
    let account = source.authority.recipientId
    let next = try altered(source.updating(.open), field: "identity", key: "requestId",
                           value: .string("next"))
    let server = PushFixture(snapshot([source, next]), account: account)
    var cache = InboxCache()
    try cache.reset(snapshot([source, next]), account: account)
    let route = NotificationRoute.receipt(source.identity.requestId,
                                          revision: source.revision.revision, state: .superseded)
    #expect(route.confirmed(by: cache) == route)
    await server.update(snapshot([source, next]), replacement: next.identity.requestId)
    let resolved = try await NotificationRouteResolver.replacement(
        for: source, cache: cache, transport: server
    )
    #expect(resolved == next)
    let other = try PushFixture(snapshot([source, next]), account: AccountId("other"))
    #expect(try await NotificationRouteResolver.replacement(for: source, cache: cache,
                                                            transport: other) == nil)
    let wrong = try altered(next, field: "identity", key: "projectId", value: .string("other"))
    for invalid in [wrong, next.updating(.superseded), next.updating(.staged)] {
        try cache.reset(snapshot([source, invalid]), account: account)
        let rejected = try await NotificationRouteResolver.replacement(
            for: source, cache: cache, transport: server
        )
        #expect(rejected == nil)
    }
}

@Test func everyReadOnlyStateCanBeConfirmedAfterRefresh() throws {
    let request = try mixedRequests()[1]
    let states: [RequestState] = [.cancelled, .expired, .superseded, .handledElsewhere,
                                  .waitingForReply, .reference, .answered]
    for state in states {
        let route = NotificationRoute.receipt(request.identity.requestId,
                                              revision: request.revision.revision, state: state)
        var cache = InboxCache()
        try cache.reset(snapshot([request.updating(state)]), account: request.authority.recipientId)
        let event = NotificationEvent(request: request, eventSeq: 1)
        #expect(NotificationRouteResolver.resolve(event, in: cache,
                                                  activeAccountId: event.accountId) == route)
        #expect(route.confirmed(by: cache) == route)
    }
}

@Test func notificationRouteRequiresCursorVersionAndRecipient() throws {
    let request = try mixedRequests()[1]
    let event = NotificationEvent(request: request, eventSeq: 2)
    let newer = try altered(request, field: "revision", key: "revision",
                            value: .number(Decimal(event.revision + 1)))
    let later = try request.updating(.open, updatedAt: Timestamp("2099-01-01T00:00:00Z"))
    let failed = NotificationRoute.unavailable(.refreshFailed)
    let missing = NotificationRoute.unavailable(.noLongerActive)
    let review = NotificationRoute.review(event.requestId, revision: event.revision)
    let rows = [
        ([request], 1, event, failed),
        ([], 2, event, missing),
        ([request.updating(.staged)], 2, event, missing),
        ([request], 2, NotificationEvent(request: newer, eventSeq: 2), failed),
        ([request], 2, NotificationEvent(request: later, eventSeq: 2), failed),
        ([request], 2, event, review),
        ([later], 2, event, review),
        (
            [newer],
            2,
            event,
            NotificationRoute.review(event.requestId, revision: event.revision + 1)
        ),
    ]
    for (requests, cursor, tap, expected) in rows {
        var cache = InboxCache()
        try cache.reset(snapshot(requests, cursor: UInt64(cursor)), account: event.accountId)
        #expect(NotificationRouteResolver.resolve(tap, in: cache,
                                                  activeAccountId: event.accountId) == expected)
        #expect(NotificationRouteResolver.resolve(tap, in: cache, activeAccountId: nil)
            == .unavailable(.wrongAccount))
    }
}

@Test func pendingAnswerOpensReceiptFromNotification() throws {
    let request = try mixedRequests()[1]
    let event = NotificationEvent(request: request, eventSeq: 1)
    var cache = InboxCache()
    try cache.reset(snapshot([request]), account: event.accountId)
    let answer = try AnswerSubmission.checked(.respond("Done"), for: request)
    cache.journal = [PendingSubmission(operation: .answer(answer))]
    let route = NotificationRouteResolver.resolve(
        event,
        in: cache,
        activeAccountId: event.accountId
    )
    #expect(route == .receipt(event.requestId, revision: event.revision, state: .open))
    #expect(route.confirmed(by: cache) == route)
}
