import CloudKit
import CryptoKit
import Foundation

public struct CloudKitAlertPayload: Sendable {
    public let event: NotificationEvent
    public let title: String
    public let body: String

    public init(event: NotificationEvent, title: String, body: String) {
        self.event = event
        self.title = title
        self.body = body
    }
}

public enum CloudKitAlertDecision {
    public static func alertable(
        _ request: DecisionRequest, after firstSave: Date, now: Date = Date()
    ) -> Bool {
        guard request.revision.state == .open,
              request.revision.updatedAt.date >= firstSave,
              request.revision.expiresAt?.date ?? .distantFuture > now
        else { return false }
        return true
    }

    public static func key(account: AccountId, request: DecisionRequest) -> String {
        key(
            account: account,
            requestId: request.identity.requestId,
            revision: request.revision.revision,
            updatedAt: request.revision.updatedAt
        )
    }

    public static func key(
        account: AccountId, requestId: RequestId, revision: UInt32, updatedAt: Timestamp
    ) -> String {
        let value = [
            account.stringValue,
            requestId.stringValue,
            String(revision),
            updatedAt.stringValue,
        ].joined(separator: "/")
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public final class CloudKitAlertStore: @unchecked Sendable {
    private struct AlertSyncContext {
        let account: AccountId
        let cache: InboxCache
        let firstSave: Date
        let now: Date
        let existing: [String: CKRecord]
    }

    public static let containerInfoKey = "MEATBOX_ICLOUD_CONTAINER"
    private static let zone = CKRecordZone.ID(zoneName: "Questions")
    private static let phoneType = "Phone"
    private static let alertType = "Alert"
    private static let phoneID = "meatbox.icloud.phone.id"

    public static var configured: Bool {
        guard let value = Bundle.main.object(forInfoDictionaryKey: containerInfoKey) as? String
        else { return false }
        return !value.isEmpty
    }

    private let container: CKContainer
    private let database: CKDatabase

    public init?() {
        guard let value = Bundle.main
            .object(forInfoDictionaryKey: Self.containerInfoKey) as? String,
            !value.isEmpty else { return nil }
        container = CKContainer(identifier: value)
        database = container.privateCloudDatabase
    }

    public func accountAvailable() async -> Bool {
        await (try? container.accountStatus()) == .available
    }

    public func registerPhone(account: AccountId?) async {
        guard await accountAvailable() else { return }
        do {
            try await ensureZone()
            let id = try phoneRecordID()
            let record: CKRecord
            if let existing = try? await database.record(for: id) {
                record = existing
            } else {
                record = CKRecord(recordType: Self.phoneType, recordID: id)
                record["firstSavedAt"] = Date() as CKRecordValue
            }
            record["accountId"] = account?.stringValue
            let result = try await database.modifyRecords(
                saving: [record], deleting: [], savePolicy: .changedKeys
            )
            for (_, value) in result.saveResults {
                _ = try? value.get()
            }
            try await saveSubscription()
        } catch {}
    }

    public func sync(account: AccountId, cache: InboxCache, now: Date = Date()) async {
        guard await accountAvailable() else { return }
        do {
            try await ensureZone()
            let phones = try await records(type: Self.phoneType)
            guard let firstSave = phones.compactMap({ phone -> Date? in
                guard phone["accountId"] as? String == account.stringValue else { return nil }
                return phone["firstSavedAt"] as? Date
            }).min() else { return }
            let existing = try await alertRecords(for: account)
            let context = AlertSyncContext(
                account: account, cache: cache, firstSave: firstSave, now: now, existing: existing
            )
            for request in cache.requests.values {
                try await saveAlert(for: request, context: context)
            }
            for (key, record) in existing {
                try await settle(key, record, context)
            }
        } catch {}
    }

    public func hasPhone(for account: AccountId) async -> Bool {
        guard await accountAvailable(), let phones = try? await records(type: Self.phoneType)
        else { return false }
        return phones.contains { $0["accountId"] as? String == account.stringValue }
    }

    public func payload(for recordName: String) async -> CloudKitAlertPayload? {
        guard await accountAvailable() else { return nil }
        do {
            let record = try await database.record(for: CKRecord.ID(
                recordName: recordName,
                zoneID: Self.zone
            ))
            guard let eventData = (record.encryptedValues["event"] as? String)
                .flatMap({ Data(base64Encoded: $0) }),
                let event = try? JSONDecoder().decode(NotificationEvent.self, from: eventData),
                let title = record.encryptedValues["title"] as? String,
                let body = record.encryptedValues["body"] as? String
            else { return nil }
            return CloudKitAlertPayload(event: event, title: title, body: body)
        } catch { return nil }
    }

    public func settledRequestIDs(for account: AccountId) async -> Set<RequestId> {
        guard await accountAvailable() else { return [] }
        do {
            let query = CKQuery(recordType: Self.alertType,
                                predicate: NSPredicate(format: "accountId == %@ AND settled == YES",
                                                       account.stringValue))
            let results = try await database.records(matching: query, inZoneWith: Self.zone,
                                                     desiredKeys: ["requestId"])
            return Set(results.matchResults.compactMap { result in
                guard let record = try? result.1.get(), let value = record["requestId"] as? String
                else { return nil }
                return try? RequestId(value)
            })
        } catch { return [] }
    }

    private static func eligible(_ request: DecisionRequest, _ since: Date, _ date: Date) -> Bool {
        CloudKitAlertDecision.alertable(request, after: since, now: date)
    }

    private func alertRecords(for account: AccountId) async throws -> [String: CKRecord] {
        let records = try await records(type: Self.alertType)
        return records.reduce(into: [:]) { result, record in
            if record["accountId"] as? String == account.stringValue {
                result[record.recordID.recordName] = record
            }
        }
    }

    private func saveAlert(for request: DecisionRequest, context: AlertSyncContext) async throws {
        guard Self.eligible(request, context.firstSave, context.now) else { return }
        let key = CloudKitAlertDecision.key(account: context.account, request: request)
        guard context.existing[key] == nil else { return }
        let event = NotificationEvent(request: request, eventSeq: context.cache.cursor ?? 0)
        let record = CKRecord(recordType: Self.alertType,
                              recordID: CKRecord.ID(recordName: key, zoneID: Self.zone))
        record["createdAt"] = context.now as CKRecordValue
        record["accountId"] = context.account.stringValue
        record["requestId"] = request.identity.requestId.stringValue
        record.encryptedValues["event"] = try JSONEncoder().encode(event).base64EncodedString()
        let copy = request.presentation.notificationCopy(artifact: false)
        record.encryptedValues["title"] = copy.title
        record.encryptedValues["body"] = copy.body
        record["settled"] = false
        let result = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged
        )
        for (_, value) in result.saveResults {
            _ = try? value.get()
        }
    }

    private func settle(
        _ key: String,
        _ record: CKRecord,
        _ context: AlertSyncContext
    ) async throws {
        let request = (record["requestId"] as? String).flatMap { requestID in
            context.cache.requests.first { $0.key.stringValue == requestID }?.value
        }
        let currentKey = request.flatMap {
            Self.eligible($0, context.firstSave, context.now)
                ? CloudKitAlertDecision.key(account: context.account, request: $0) : nil
        }
        if currentKey != key {
            record["settledAt"] = (record["settledAt"] as? Date) ?? context.now
            record["settled"] = true
            let result = try await database.modifyRecords(
                saving: [record], deleting: [], savePolicy: .changedKeys
            )
            for (_, value) in result.saveResults {
                _ = try? value.get()
            }
        }
        if isExpired(record, now: context.now) {
            _ = try? await database.delete(withRecordID: record.recordID)
        }
    }

    private func isExpired(_ record: CKRecord, now: Date) -> Bool {
        guard let settled = record["settledAt"] as? Date else { return false }
        return settled.addingTimeInterval(86400) < now
    }

    private func phoneRecordID() throws -> CKRecord.ID {
        let defaults = UserDefaults.standard
        let value: String
        if let saved = defaults.string(forKey: Self.phoneID) {
            value = saved
        } else {
            value = UUID().uuidString
            defaults.set(value, forKey: Self.phoneID)
        }
        return CKRecord.ID(recordName: "phone-\(value)", zoneID: Self.zone)
    }

    private func ensureZone() async throws {
        _ = try? await database.save(CKRecordZone(zoneID: Self.zone))
    }

    private func saveSubscription() async throws {
        let info = CKSubscription.NotificationInfo()
        info.alertBody = "Open Meatbox to review a question."
        info.shouldSendMutableContent = true
        info.soundName = "default"
        let query = CKQuerySubscription(recordType: Self.alertType,
                                        predicate: NSPredicate(value: true),
                                        subscriptionID: "ios-alert-query",
                                        options: [.firesOnRecordCreation])
        query.zoneID = Self.zone
        query.notificationInfo = info
        _ = try? await database.save(query)
    }

    private func records(type: String) async throws -> [CKRecord] {
        let query = CKQuery(recordType: type, predicate: NSPredicate(value: true))
        var result = try await database.records(matching: query, inZoneWith: Self.zone)
        var records = result.matchResults.compactMap { try? $0.1.get() }
        while let cursor = result.queryCursor {
            result = try await database.records(continuingMatchFrom: cursor)
            records += result.matchResults.compactMap { try? $0.1.get() }
        }
        return records
    }
}
