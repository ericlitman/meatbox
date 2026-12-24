import CloudKit
import CryptoKit
import Foundation

public enum RelayReply: Equatable, Sendable {
    case absent
    case waiting
    case accepted
    case rejected(code: String)
}

public protocol RelayTransport: InboxTransport {
    func send(_ pending: PendingSubmission) async throws
    func reply(for key: IdempotencyKey) async throws -> RelayReply
    func forget(_ key: IdempotencyKey) async throws
}

struct CloudInboxCopy: Codable {
    let account: ServerAccount
    let snapshot: SyncSnapshot
}

struct CloudAnswerReply: Codable {
    let code: String?
}

public actor CloudInbox {
    struct Header {
        let cursor: UInt64
        let configVersion: UInt64

        init(_ record: CKRecord) {
            cursor = UInt64(record["cursor"] as Int64? ?? 0)
            configVersion = UInt64(record["configVersion"] as Int64? ?? 0)
        }

        func isBehind(_ snapshot: SyncSnapshot) -> Bool {
            snapshot.cursor > cursor ||
                (snapshot.cursor == cursor && snapshot.configVersion > configVersion)
        }
    }

    private static let zone = CKRecordZone.ID(zoneName: "Inbox")
    private static let headerKeys = ["cursor", "configVersion"]

    private let container: CKContainer
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var owners: [CKRecord.ID: ServerAccount] = [:]
    private var token: CKServerChangeToken?

    private var database: CKDatabase {
        container.privateCloudDatabase
    }

    public init?(bundle: Bundle = .main) {
        guard let container = CloudKitAlerts.container(bundle: bundle) else { return nil }
        self.container = container
    }

    private static func inbox(_ account: AccountId) -> CKRecord.ID {
        CKRecord.ID(recordName: AccountDirectory.slug(account), zoneID: zone)
    }

    private static func answer(_ key: IdempotencyKey) -> CKRecord.ID {
        CKRecord.ID(recordName: "ans-" + AccountDirectory.slug(key), zoneID: zone)
    }

    private static func isMissing(_ error: CKError) -> Bool {
        error.code == .unknownItem || CloudKitAlerts.staleZone.contains(error.code)
    }

    private func pull() async throws -> Bool {
        do {
            while true {
                let page = try await database.recordZoneChanges(
                    inZoneWith: Self.zone, since: token,
                    desiredKeys: Self.headerKeys + ["account", "submission", "reply"]
                )
                for (id, result) in page.modificationResultsByID {
                    records[id] = try result.get().record
                }
                for deletion in page.deletions {
                    records[deletion.recordID] = nil
                }
                token = page.changeToken
                guard page.moreComing else { return true }
            }
        } catch let error as CKError where CloudKitAlerts.staleZone.contains(error.code) {
            records = [:]
            token = nil
            return error.code == .changeTokenExpired ? try await pull() : false
        }
    }
}

public extension CloudInbox {
    func open() async throws {
        _ = try await database.save(CKRecordZone(zoneID: Self.zone))
    }

    func accounts() async throws -> [ServerAccount] {
        guard try await pull() else { return [] }
        let inboxes = records.values.filter { $0.recordType == "Inbox" }
            .sorted { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast)
            }
        var found: [ServerAccount] = []
        for inbox in inboxes {
            let owner = if let known = owners[inbox.recordID] {
                known
            } else {
                try await copy(inbox.recordID).account
            }
            owners[inbox.recordID] = owner
            found.append(owner)
        }
        return found.filter { !SyncedEnrollmentStore.dismissed($0.id) }
    }

    func send(_ pending: PendingSubmission, for account: AccountId) async throws {
        let record = CKRecord(recordType: "Answer", recordID: Self.answer(pending.key))
        record["account"] = AccountDirectory.slug(account)
        record.encryptedValues["submission"] = try JSONEncoder().encode(pending)
        try await CloudKitAlerts.create(record, in: database)
    }

    func reply(for key: IdempotencyKey) async throws -> RelayReply {
        do {
            let record = try await database.record(for: Self.answer(key))
            guard let data = record.encryptedValues["reply"] as Data? else { return .waiting }
            let reply = try JSONDecoder().decode(CloudAnswerReply.self, from: data)
            return reply.code.map { .rejected(code: $0) } ?? .accepted
        } catch let error as CKError where Self.isMissing(error) {
            return .absent
        }
    }

    func forget(_ key: IdempotencyKey) async throws {
        try await delete(Self.answer(key))
    }

    private func delete(_ id: CKRecord.ID) async throws {
        do {
            try await database.deleteRecord(withID: id)
        } catch let error as CKError where Self.isMissing(error) {}
    }

    private func copy(_ id: CKRecord.ID) async throws -> CloudInboxCopy {
        let record = try await database.record(for: id)
        guard let file = (record["copy"] as? CKAsset)?.fileURL else {
            throw CKError(.assetFileNotFound)
        }
        return try JSONDecoder().decode(CloudInboxCopy.self, from: Data(contentsOf: file))
    }

    internal func copy(for account: AccountId) async throws -> CloudInboxCopy {
        try await copy(Self.inbox(account))
    }

    internal func header(for account: AccountId) async throws -> Header {
        try await Header(header(Self.inbox(account)))
    }

    private func header(_ id: CKRecord.ID) async throws -> CKRecord {
        let results = try await database.records(for: [id], desiredKeys: Self.headerKeys)
        guard let record = try results[id]?.get() else { throw CKError(.unknownItem) }
        return record
    }

    private func edited(_ id: CKRecord.ID) -> CKRecord? {
        records[id]?.copy() as? CKRecord
    }
}

public extension CloudInbox {
    /// Delivers waiting answers and publishes the inbox.
    /// Returns whether an iPhone reads the inbox through iCloud.
    func serve(
        _ account: ServerAccount, cache: InboxCache,
        refresh: @Sendable () async throws -> InboxCache,
        submit: @Sendable (PendingSubmission) async throws -> SubmissionReceipt
    ) async throws -> Bool {
        guard try await pull() else { return false }
        let slug = AccountDirectory.slug(account.id)
        var replies: [CKRecord.ID: CloudAnswerReply] = [:]
        for record in records.values where record["account"] as String? == slug {
            guard record.encryptedValues["reply"] as Data? == nil,
                  let data = record.encryptedValues["submission"] as Data?,
                  let pending = try? JSONDecoder().decode(PendingSubmission.self, from: data)
            else { continue }
            do {
                _ = try await submit(pending)
                replies[record.recordID] = CloudAnswerReply(code: nil)
            } catch {
                guard let (code, _) = SyncEngine.permanentRejection(error) else {
                    CloudKitAlerts.log.error("Delivering an answer failed: \(error)")
                    continue
                }
                replies[record.recordID] = CloudAnswerReply(code: code)
            }
        }
        let current = replies.isEmpty ? cache : try await refresh()
        if let snapshot = current.snapshot {
            try await publish(CloudInboxCopy(account: account, snapshot: snapshot))
        }
        for (id, reply) in replies {
            guard let record = edited(id) else { continue }
            record.encryptedValues["reply"] = try JSONEncoder().encode(reply)
            do {
                _ = try await database.save(record)
            } catch let error as CKError
                where error.code == .serverRecordChanged || Self.isMissing(error) {}
        }
        return true
    }

    func deleteAccount(_ account: AccountId) async throws {
        guard try await pull() else { return }
        let slug = AccountDirectory.slug(account)
        for record in records.values where record["account"] as String? == slug {
            try await delete(record.recordID)
        }
        try await delete(Self.inbox(account))
    }

    private func publish(_ copy: CloudInboxCopy) async throws {
        let id = Self.inbox(copy.account.id)
        let file = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        while true {
            let record = edited(id) ?? CKRecord(recordType: "Inbox", recordID: id)
            guard record.recordChangeTag == nil || Header(record).isBehind(copy.snapshot)
            else { return }
            try JSONEncoder().encode(copy).write(to: file)
            record["cursor"] = Int64(copy.snapshot.cursor)
            record["configVersion"] = Int64(copy.snapshot.configVersion)
            record["copy"] = CKAsset(fileURL: file)
            do {
                records[id] = try await database.save(record)
                return
            } catch let error as CKError where error.code == .serverRecordChanged {
                records[id] = try await header(id)
            }
        }
    }
}

public actor CloudInboxTransport: RelayTransport, PushInboxTransport, LiveSyncTransport {
    private let inbox: CloudInbox
    private let account: AccountId

    public nonisolated var accountId: AccountId? {
        account
    }

    public init(_ inbox: CloudInbox, account: AccountId) {
        self.inbox = inbox
        self.account = account
    }

    public func snapshot() async throws -> SyncSnapshot {
        try await inbox.copy(for: account).snapshot
    }

    public func changes(cursor: UInt64) async throws -> SyncPage {
        let header = try await inbox.header(for: account)
        guard header.cursor <= cursor else { throw InboxError.cursorExpired }
        return SyncPage(cursor: cursor, hasMore: false, configVersion: header.configVersion,
                        changes: [])
    }

    public func config(etag _: String?) async throws -> (config: InboxConfig, etag: String)? {
        let copy = try await inbox.copy(for: account)
        let config = InboxConfig(
            accountId: copy.account.id, accountDisplayName: copy.account.name,
            publicUrl: copy.account.endpoint, publicKeyEd25519: copy.account.key,
            configVersion: copy.snapshot.configVersion, projects: copy.snapshot.projects,
            aliases: [], bindings: []
        )
        return (config, "")
    }

    public func submit(_: PendingSubmission) throws -> SubmissionReceipt {
        throw InboxError.invalidAction("relayed")
    }

    public func send(_ pending: PendingSubmission) async throws {
        try await inbox.send(pending, for: account)
    }

    public func reply(for key: IdempotencyKey) async throws -> RelayReply {
        try await inbox.reply(for: key)
    }

    public func forget(_ key: IdempotencyKey) async throws {
        try await inbox.forget(key)
    }

    public func registerPush(_: PushRegistration) {}

    public func deletePush(deviceId _: DeviceId) {}

    public func setActiveReview(_: RequestId?, ttlSeconds _: Int) {}

    public func notificationStatus() -> PushStatus {
        PushStatus(pushAvailable: false, providerStatus: .disabled, registered: false,
                   pushEnabled: false, lastApnsAcceptedAt: nil, lastApnsStatus: nil)
    }

    public func replacementRequestId(for _: RequestId) -> RequestId? {
        nil
    }

    public func waitForPublications(
        connectionId _: String, cursor: UInt64, seenSeq _: UInt64, configVersion: UInt64?,
        waitSeconds: Int
    ) async throws -> [LivePublication]? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(waitSeconds))
        repeat {
            try await Task.sleep(for: .seconds(2))
            let header = try await inbox.header(for: account)
            if header.cursor > cursor || header.configVersion > configVersion ?? 0 {
                break
            }
        } while ContinuousClock.now < deadline
        return []
    }

    public func handled(eventSeqs _: [UInt64]) {}

    public func releaseLiveSync(connectionId _: String) {}
}
