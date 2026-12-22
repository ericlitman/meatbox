import Foundation
@testable import MeatboxCore
import Testing

actor ServiceTransport: InboxTransport, DraftTransport, LiveSyncTransport {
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
final class ServiceFixture {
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
