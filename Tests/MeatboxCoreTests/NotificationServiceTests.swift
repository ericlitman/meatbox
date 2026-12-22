import CryptoKit
import Foundation
@testable import MeatboxCore
import os
import Testing

private actor ServiceTransport: InboxTransport, DraftTransport, LiveSyncTransport {
    nonisolated let accountId: AccountId?
    nonisolated let pullStarted: AsyncStream<Void>
    private let signalPull: AsyncStream<Void>.Continuation
    let initial: SyncSnapshot
    private(set) var calls: [String] = []
    private var failure: String?

    init(_ request: DecisionRequest) {
        initial = MeatboxCoreTests.snapshot([request])
        accountId = request.authority.recipientId
        (pullStarted, signalPull) = AsyncStream<Void>.makeStream()
    }

    func snapshot() -> SyncSnapshot {
        calls.append("snapshot")
        return initial
    }

    func fail(_ scenario: String) {
        failure = scenario
    }

    func changes(cursor: UInt64) async throws -> SyncPage {
        calls.append("changes")
        signalPull.finish()
        switch failure {
        case "offline": throw URLError(.notConnectedToInternet)
        case "slow": try await Task.sleep(for: .seconds(60))
        default: break
        }
        return SyncPage(cursor: cursor, hasMore: false, configVersion: 1, changes: [])
    }

    func config(etag _: String?) -> (config: InboxConfig, etag: String)? {
        calls.append("config")
        return nil
    }

    func submit(_: PendingSubmission) throws -> SubmissionReceipt {
        calls.append("submit")
        throw InboxError.wrongAccount
    }

    func putDraft(_: DraftDocument, expectedVersion _: UInt64) throws -> RemoteDraft {
        calls.append("draft")
        throw InboxError.wrongAccount
    }

    func waitForPublications(
        connectionId _: String, cursor _: UInt64, seenSeq _: UInt64, configVersion _: UInt64?,
        waitSeconds _: Int
    ) -> [LivePublication]? {
        calls.append("wait")
        return nil
    }

    func handled(eventSeqs _: [UInt64]) {
        calls.append("handled")
    }

    func releaseLiveSync(connectionId _: String) {
        calls.append("release")
    }
}

@MainActor
private final class ServiceFixture {
    let root = testDirectory()
    let storage: AppGroupStorage
    let request: DecisionRequest
    let transport: ServiceTransport
    let credentials = InMemoryCredentialStore()
    let account: AccountDirectory
    let event: NotificationEvent

    init(_ state: RequestState = .open) throws {
        request = try mixedRequests()[1].updating(state)
        event = NotificationEvent(request: request, eventSeq: 1)
        transport = ServiceTransport(request)
        let container = root
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        storage = try AppGroupStorage.resolve(
            declaredGroup: "group.example", containerURL: { _ in container },
            legacyRoot: root.appending(path: "legacy"), allowMigration: true,
            legacyDefaults: defaults
        )
        let owner = request.authority.recipientId
        account = AccountDirectory(root: storage.root, accountId: owner)
        credentials.setToken("owner", for: owner)
        try storage.saveAccounts([ServerAccount(id: owner, name: "", endpoint: root, key: "")])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func activateAnotherAccount() throws {
        let other = try ServerAccount(id: AccountId("other"), name: "", endpoint: root, key: "")
        try storage.saveAccounts([other] + storage.loadAccounts())
    }

    func processor(_ probes: CardReadinessProbes) -> NotificationServiceProcessor {
        NotificationServiceProcessor(
            storage: { self.storage },
            credentials: { _ in self.credentials },
            transport: { _, _, _ in self.transport },
            probes: probes
        )
    }

    func process(
        _ event: NotificationEvent?, probes: CardReadinessProbes,
        expireAfter: AsyncStream<Void>? = nil
    ) async -> NotificationServiceResult {
        let processor = processor(probes)
        var expiry: Task<Void, Never>?
        defer { expiry?.cancel() }
        return await withCheckedContinuation { continuation in
            let delivery = NotificationServiceDelivery { continuation.resume(returning: $0) }
            expiry = expireAfter.map { signal in
                Task.detached {
                    for await _ in signal {}
                    guard !Task.isCancelled else { return }
                    delivery.expire()
                }
            }
            delivery.start { limit in
                await processor.process(event, delivery: delivery, until: limit)
            }
        }
    }
}

private extension NotificationServiceResult {
    var content: NotificationServiceContent? {
        guard case let .replacement(content) = self else { return nil }
        return content
    }
}

@MainActor
struct NotificationServiceTests {
    private var noProbes: CardReadinessProbes {
        CardReadinessProbes(prepareSummary: { _, _ in Issue.record("Unexpected summary") },
                            prepareThumbnail: { _, _ in Issue.record("Unexpected thumbnail") })
    }

    @Test func persistenceAndBothProbesPrecedeDelivery() async throws {
        let fixture = try ServiceFixture()
        let event = fixture.event
        let request = fixture.request
        let file = fixture.account.directory.appending(path: "inbox.json")
        var prepared: Set<String> = []
        let result = await fixture.process(event, probes: CardReadinessProbes(
            prepareSummary: { id, _ in
                let cache = try? fixture.account.load(InboxCache.self, at: file)
                #expect(cache?.requests[id] == request)
                prepared.insert("summary")
            }, prepareThumbnail: { _, _ in prepared.insert("image") }
        ))
        #expect(prepared == ["summary", "image"])
        #expect(await fixture.transport.calls == ["snapshot", "changes"])
        let cache = try #require(try fixture.account.load(InboxCache.self, at: file))
        var policy = NotificationPolicyEngine()
        var state = NotificationState()
        state.permission = .authorized
        let proposed = policy.alert(for: event, activeAccountId: event.accountId,
                                    cache: cache, state: state)
        let alert = try #require(proposed)
        #expect(result == .replacement(NotificationServiceContent(
            title: alert.title, body: alert.body, badge: 1, keepSound: true
        )))
    }

    @Test(arguments: [RequestState.answered, .cancelled, .expired, .superseded])
    func settledCardsReplaceAlert(state: RequestState) async throws {
        let fixture = try ServiceFixture(state)
        let result = try #require(await fixture.process(fixture.event, probes: noProbes).content)
        let expected: [RequestState: String] = [
            .answered: "Already answered", .cancelled: "Decision cancelled",
            .expired: "Decision expired", .superseded: "Decision updated",
        ]
        #expect(result.body == expected[state])
        #expect(!result.keepSound)
        #expect(result.badge == 0)
    }

    @Test(arguments: ["muted", "snoozed", "queued", "asked"])
    func pullOnlyLeavesOutgoingWorkAlone(scenario: String) async throws {
        let fixture = try ServiceFixture()
        let request = fixture.request
        let app = try SyncEngine(account: fixture.account, transport: fixture.transport)
        try await app.pullOnly()
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = "local"
        await app.draftSync?.cancelAll()
        try app.drafts.edit(draft)
        switch scenario {
        case "muted": try await app.mute(request.identity.projectId, muted: true)
        case "snoozed": try await app.snooze(fixture.event.requestId, until: .distantFuture)
        case "asked":
            try await InboxActionController(engine: app)
                .askBack(AskBackComposerModel(text: "Which scale?"), for: request)
        default: try await InboxActionController(engine: app).answer(.respond("wait"), for: request)
        }
        let result = try #require(await fixture.process(fixture.event, probes: noProbes).content)
        let original = request.presentation.notificationCopy(artifact: false).body
        #expect(result.body == (scenario == "queued" ? "Already answered" : original))
        #expect(!result.keepSound)
        #expect(await fixture.transport.calls == ["snapshot", "changes", "changes"])
        try await app.reloadFromDisk()
        let cache = try await app.current().0
        #expect(cache.journal.count == (["queued", "asked"].contains(scenario) ? 1 : 0))
        #expect(try app.drafts.load(fixture.event.requestId, revision: 1)?.unsynced == true)
    }

    @Test(arguments: ["invalid", "unpaired", "switched", "inaccessible"])
    func unverifiedEventLeavesBadgeAlone(scenario: String) async throws {
        let fixture = try ServiceFixture()
        var event: NotificationEvent? = fixture.event
        switch scenario {
        case "invalid": event = NotificationEvent(userInfo: [:])
        case "unpaired": fixture.credentials.setToken(nil, for: fixture.event.accountId)
        case "switched":
            let other = try ServerAccount(id: AccountId("other"), name: "", endpoint: fixture.root,
                                          key: "")
            try fixture.storage.saveAccounts([other])
        default:
            try Data("{".utf8).write(to: fixture.storage.root.appending(path: "accounts.json"))
        }
        #expect(await fixture.process(event, probes: noProbes) == .neutralFallback)
    }

    @Test func updateBeforeFirstLaunchKeepsOriginalAlert() async throws {
        let fixture = try ServiceFixture()
        try FileManager.default.removeItem(at: fixture.storage.root)
        #expect(await fixture.process(fixture.event, probes: noProbes) == .original)
    }

    @Test func inactivePairedAccountKeepsOriginalAlert() async throws {
        let fixture = try ServiceFixture()
        try fixture.activateAnotherAccount()
        #expect(await fixture.process(fixture.event, probes: noProbes) == .original)
    }

    @Test func switchingToAnotherAccountKeepsOriginalAlert() async throws {
        let fixture = try ServiceFixture()
        let result = await fixture.process(fixture.event, probes: CardReadinessProbes(
            prepareSummary: { _, _ in },
            prepareThumbnail: { _, _ in try fixture.activateAnotherAccount() }
        ))
        #expect(result == .original)
    }

    @Test(arguments: ["uncovered", "offline", "slow"])
    func failedPullKeepsOriginalAlert(scenario: String) async throws {
        let fixture = try ServiceFixture()
        await fixture.transport.fail(scenario)
        let event = NotificationEvent(request: fixture.request,
                                      eventSeq: scenario == "uncovered" ? 2 : 1)
        let result = await fixture.process(
            event, probes: noProbes,
            expireAfter: scenario == "slow" ? fixture.transport.pullStarted : nil
        )
        #expect(result == .original)
        #expect(await fixture.transport.calls == ["snapshot", "changes"])
    }

    @Test(arguments: ["switch", "revoke", "answer"])
    func rechecksAccountAndDecisionAfterProbes(scenario: String) async throws {
        let fixture = try ServiceFixture()
        let result = await fixture.process(fixture.event, probes: CardReadinessProbes(
            prepareSummary: { _, _ in }, prepareThumbnail: { _, _ in
                switch scenario {
                case "switch": try fixture.storage.saveAccounts([])
                case "revoke": fixture.credentials.setToken(nil, for: fixture.event.accountId)
                default:
                    let app = try SyncEngine(account: fixture.account,
                                             transport: ReplayTransport(snapshot([fixture.request]),
                                                                        drops: 0))
                    try await InboxActionController(engine: app).answer(.respond("done"),
                                                                        for: fixture.request)
                    try await app.synchronize()
                }
            }
        ))
        if scenario == "answer" {
            let content = try #require(result.content)
            #expect(content.body == "Already answered" && content.badge == 0 && !content.keepSound)
        } else {
            #expect(result == .neutralFallback)
        }
    }

    @Test(arguments: [false, true])
    func expirationClaimsOnceOutsideLock(system: Bool) async {
        let responses = OSAllocatedUnfairLock(initialState: [NotificationServiceResult]())
        let holder = OSAllocatedUnfairLock<NotificationServiceDelivery?>(initialState: nil)
        let (started, start) = AsyncStream<Void>.makeStream()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let (sent, send) = AsyncStream<Void>.makeStream()
        var release: CheckedContinuation<Void, Never>?
        let delivery = NotificationServiceDelivery { content in
            holder.withLock { $0 }?.expire()
            responses.withLock { $0.append(content) }
            send.finish()
        }
        holder.withLock { $0 = delivery }
        let best = NotificationServiceResult.replacement(NotificationServiceContent(
            title: "Ready", body: "Review", badge: 2, keepSound: true
        ))
        delivery.updateBestAttempt(best)
        delivery.start(budget: system ? .seconds(25) : .milliseconds(100)) { _ in
            await withCheckedContinuation {
                release = $0
                start.finish()
            }
            finish.finish()
            return .neutralFallback
        }
        if system {
            for await _ in started {}
            delivery.expire()
        }
        for await _ in sent {}
        #expect(responses.withLock { $0 } == [best])
        if let release {
            release.resume()
            for await _ in finished {}
        }
        delivery.expire()
        #expect(responses.withLock { $0 } == [best])
    }

    @Test func isolatedDownloadsKeepMainAppPartialAndBlobs() async throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try UploadServer(blob: .interruptedOnce)
        let client = try await UploadClient(server.start(), root: root)
        let partial = try client.partial("abc")
        let blob = try client.leasedBlob("other").url
        let files = try AttachmentStore(transport: client.transport, byteLimit: .max,
                                        isolatedPartials: true)
        let interrupted = try? await files.file(for: client.media)
        #expect(interrupted == nil)
        let file = try await files.file(for: client.media)
        #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
        #expect(try Data(contentsOf: partial) == Data("abc".utf8))
        #expect(try Data(contentsOf: blob) == Data("other".utf8))
        #expect(server.ranges.withLock { $0 } == ["", ""])
        let folder = partial.deletingLastPathComponent()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path)
            == [partial.lastPathComponent])
    }
}

func imageRequest(bytes: Data, size: Int) throws -> DecisionRequest {
    let digest = "sha256:" + SHA256.hash(data: bytes).hex
    let attachment: JSONValue = .object([
        "id": .string("image"), "mediaType": .string("image/png"),
        "accessibleDescription": .string("Sample"), "blindSafe": .bool(true),
        "availability": .object([
            "kind": .string("present"), "digest": .string(digest),
            "byteSize": .number(Decimal(size)),
        ]),
    ])
    return try altered(mixedRequests()[0], field: "evidence", key: "attachments",
                       value: .array([attachment]))
}

extension NotificationServiceTests {
    @Test func oversizedThumbnailIsSkipped() async throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try UploadServer()
        let client = try await UploadClient(server.start(), root: root)
        let request = try imageRequest(bytes: Data("abcdef".utf8), size: 10 * 1024 * 1024 + 1)
        let harness = try ControllerHarness([request])
        try await harness.store.refresh()
        let row = try #require(harness.store.projection[.toAnswer].first)
        #expect(row.thumbnailMedia(in: request) != nil)
        let probes = try NotificationServiceProcessor.serviceProbes(client.transport)
        await probes.prepareThumbnail(row.id, harness.store)
        #expect(server.ranges.withLock { $0.isEmpty })
    }
}
