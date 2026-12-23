import CloudKit
import CryptoKit
import Foundation
import os

public enum CloudAlertPolicy {
    public static func alertable(
        _ request: DecisionRequest, since firstSaved: Date, now: Date = Date()
    ) -> Bool {
        [.open, .reference].contains(request.revision.state)
            && request.revision.updatedAt.date >= firstSaved
            && request.revision.expiresAt?.date ?? .distantFuture > now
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

    public func available() async -> Bool {
        await (try? container.accountStatus()) == .available
    }

    public func registerPhone() async throws {
        _ = try await database.save(CKRecordZone(zoneID: Self.zone))
        let phone = CKRecord(recordType: "Phone", recordID: Self.phone)
        phone["firstSavedAt"] = Date()
        try await create(phone)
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

    /// Returns whether a phone has asked for alerts.
    public func sync(_ cache: InboxCache, account: AccountId) async throws -> Bool {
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
        let requests = cache.requests.values
            .filter { CloudAlertPolicy.alertable($0, since: since, now: now) }
        let current = Dictionary(uniqueKeysWithValues: requests.map {
            (CloudAlertPolicy.key(for: $0), $0)
        })
        for (name, request) in current where records[name] == nil {
            try await create(alert(request, name: name, cursor: cache.cursor ?? 0))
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
        return true
    }

    private func alert(
        _ request: DecisionRequest, name: String, cursor: UInt64
    ) throws -> CKRecord {
        let record = CKRecord(recordType: "Alert",
                              recordID: CKRecord.ID(recordName: name, zoneID: Self.zone))
        let artifact = if case .artifact = request.interaction {
            true
        } else {
            false
        }
        let copy = request.presentation.notificationCopy(artifact: artifact)
        record["account"] = request.authority.recipientId.stringValue
        record.encryptedValues["title"] = copy.title
        record.encryptedValues["body"] = copy.body
        record.encryptedValues["event"] = try JSONEncoder()
            .encode(NotificationEvent(request: request, eventSeq: cursor))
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
