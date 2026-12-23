import CloudKit
import CryptoKit
import Foundation
import os

public enum CloudAlertPolicy {
    static func content(
        for request: DecisionRequest, in cache: InboxCache, account: AccountId,
        since firstSaved: Date, now: Date = Date()
    ) throws -> CloudAlertContent? {
        let event = NotificationEvent(request: request, eventSeq: cache.cursor ?? 0)
        guard request.revision.updatedAt.date >= firstSaved,
              let copy = NotificationPolicyEngine.alertCopy(
                  for: event, activeAccountId: account, cache: cache, allowArtifacts: false,
                  now: now
              ) else { return nil }
        return try CloudAlertContent(title: copy.title, body: copy.body,
                                     event: JSONEncoder().encode(event))
    }

    public static func key(for request: DecisionRequest) -> String {
        let value = [
            request.authority.recipientId.stringValue,
            request.identity.requestId.stringValue,
            String(request.revision.revision),
            request.revision.updatedAt.stringValue,
        ].joined(separator: "/")
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct CloudAlertContent: Sendable {
    public let title: String
    public let body: String
    public let event: Data
}

public actor CloudKitAlerts {
    public static let log = Logger(subsystem: "Meatbox", category: "CloudAlerts")
    private static let zone = CKRecordZone.ID(zoneName: "Alerts")
    private static let phone = CKRecord.ID(recordName: "phone", zoneID: zone)
    private static let subscription = "alert"
    private static let staleZone: [CKError.Code] = [
        .zoneNotFound, .userDeletedZone, .changeTokenExpired,
    ]

    private let container: CKContainer
    private var records: [String: CKRecord] = [:]
    private var token: CKServerChangeToken?

    private var database: CKDatabase {
        container.privateCloudDatabase
    }

    public init?(bundle: Bundle = .main) {
        guard let identifier = bundle.object(forInfoDictionaryKey: "ICloudContainer") as? String,
              !identifier.isEmpty else { return nil }
        container = CKContainer(identifier: identifier)
    }

    public static func recordName(from userInfo: [AnyHashable: Any]) -> String? {
        guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo)
            as? CKQueryNotification, notification.subscriptionID == subscription
        else { return nil }
        return notification.recordID?.recordName
    }

    public static func storageIsFull(_ error: any Error) -> Bool {
        (error as? CKError)?.code == .quotaExceeded
    }

    public func available() async -> Bool {
        await (try? container.accountStatus()) == .available
    }

    public func registerPhone() async throws {
        _ = try await database.save(CKRecordZone(zoneID: Self.zone))
        let phone = CKRecord(recordType: "Phone", recordID: Self.phone)
        phone["firstSavedAt"] = Date()
        do {
            try await subscribe()
        } catch let error as CKError where error.code == .unknownItem {
            // CloudKit rejects a subscription to a record type that no record has used yet.
            try await create(phone)
            throw error
        }
        try await create(phone)
    }

    private func subscribe() async throws {
        let info = CKSubscription.NotificationInfo()
        info.title = "Meatbox"
        info.alertBody = "New decision waiting"
        info.soundName = "default"
        info.shouldSendMutableContent = true
        let query = CKQuerySubscription(
            recordType: "Alert", predicate: NSPredicate(value: true),
            subscriptionID: Self.subscription, options: [.firesOnRecordCreation]
        )
        query.zoneID = Self.zone
        query.notificationInfo = info
        _ = try await database.save(query)
    }

    public func content(for recordName: String) async throws -> CloudAlertContent? {
        let record = try await database.record(
            for: CKRecord.ID(recordName: recordName, zoneID: Self.zone)
        )
        guard let title = record.encryptedValues["title"] as String?,
              let body = record.encryptedValues["body"] as String?,
              let event = record.encryptedValues["event"] as Data? else { return nil }
        return CloudAlertContent(title: title, body: body, event: event)
    }

    public func settledRecordNames() async throws -> Set<String> {
        try await pull()
        return Set(records.values.filter { $0["settledAt"] != nil }.map(\.recordID.recordName))
    }

    /// Returns whether a phone depends on this Mac for alerts.
    public func sync(
        _ cache: InboxCache, account: AccountId, serverSendsAlerts: Bool
    ) async throws -> Bool {
        do {
            try await pull()
        } catch let error as CKError where Self.staleZone.contains(error.code) {
            records = [:]
            token = nil
            return false
        }
        let now = Date()
        guard let since = records[Self.phone.recordName]?["firstSavedAt"] as? Date
        else { return false }
        var current: [String: CloudAlertContent] = [:]
        for request in cache.requests.values {
            current[CloudAlertPolicy.key(for: request)] = try CloudAlertPolicy.content(
                for: request, in: cache, account: account, since: since, now: now
            )
        }
        for (name, content) in current where records[name] == nil && !serverSendsAlerts {
            try await create(alert(content, name: name, account: account))
        }
        let past = records.filter { name, record in
            record["account"] == account.stringValue && current[name] == nil
        }
        for record in past.values {
            if let settled = record["settledAt"] as? Date {
                if now.timeIntervalSince(settled) > 86400 {
                    try await database.deleteRecord(withID: record.recordID)
                }
            } else {
                record["settledAt"] = now
                _ = try await database.save(record)
            }
        }
        return !serverSendsAlerts
    }

    private func alert(
        _ content: CloudAlertContent, name: String, account: AccountId
    ) -> CKRecord {
        let record = CKRecord(recordType: "Alert",
                              recordID: CKRecord.ID(recordName: name, zoneID: Self.zone))
        record["account"] = account.stringValue
        record.encryptedValues["title"] = content.title
        record.encryptedValues["body"] = content.body
        record.encryptedValues["event"] = content.event
        return record
    }

    private func create(_ record: CKRecord) async throws {
        let result = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged
        )
        do { _ = try result.saveResults[record.recordID]?.get() } catch let error as CKError
            where error.code == .serverRecordChanged {}
    }

    private func pull() async throws {
        while true {
            let page = try await database.recordZoneChanges(inZoneWith: Self.zone, since: token)
            for result in page.modificationResultsByID.values {
                let record = try result.get().record
                records[record.recordID.recordName] = record
            }
            for deletion in page.deletions {
                records[deletion.recordID.recordName] = nil
            }
            token = page.changeToken
            guard page.moreComing else { return }
        }
    }
}
