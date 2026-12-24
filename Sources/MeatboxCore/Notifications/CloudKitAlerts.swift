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
        return try CloudAlertContent(
            title: copy.title, body: copy.body,
            event: JSONEncoder().encode(CloudAlertEvent(
                event: event, projectId: request.identity.projectId
            ))
        )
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

struct CloudAlertEvent: Codable {
    private enum CodingKeys: CodingKey {
        case projectId
    }

    let event: NotificationEvent
    let projectId: ProjectId

    init(event: NotificationEvent, projectId: ProjectId) {
        self.event = event
        self.projectId = projectId
    }

    init(from decoder: any Decoder) throws {
        event = try NotificationEvent(from: decoder)
        projectId = try decoder.container(keyedBy: CodingKeys.self)
            .decode(ProjectId.self, forKey: .projectId)
    }

    func encode(to encoder: any Encoder) throws {
        try event.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(projectId, forKey: .projectId)
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: userInfo),
              let alert = try? JSONDecoder().decode(Self.self, from: data)
        else { return nil }
        self = alert
    }
}

public actor CloudKitAlerts {
    public static let log = Logger(subsystem: "Meatbox", category: "CloudAlerts")
    private static let zone = CKRecordZone.ID(zoneName: "Alerts")
    private static let placeholder = CKRecord.ID(recordName: "placeholder", zoneID: zone)
    private static let subscription = "alert"
    static let staleZone: [CKError.Code] = [
        .zoneNotFound, .userDeletedZone, .changeTokenExpired,
    ]

    private let container: CKContainer
    private var records: [String: CKRecord] = [:]
    private var announced: Set<String> = []
    private var token: CKServerChangeToken?

    private var database: CKDatabase {
        container.privateCloudDatabase
    }

    public init?(bundle: Bundle = .main) {
        guard let container = Self.container(bundle: bundle) else { return nil }
        self.container = container
    }

    static func container(bundle: Bundle) -> CKContainer? {
        guard let identifier = bundle.object(forInfoDictionaryKey: "ICloudContainer") as? String,
              !identifier.isEmpty else { return nil }
        return CKContainer(identifier: identifier)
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

    public static func isDeleted(_ error: any Error) -> Bool {
        (error as? CKError)?.code == .unknownItem
    }

    public func available() async -> Bool {
        await (try? container.accountStatus()) == .available
    }

    public func registerPhone(_ device: DeviceId) async throws {
        _ = try await database.save(CKRecordZone(zoneID: Self.zone))
        do {
            try await subscribe()
        } catch let error as CKError where error.code == .unknownItem {
            // CloudKit rejects a subscription to a record type that no record has used yet.
            try await Self.create(CKRecord(recordType: "Alert", recordID: Self.placeholder),
                                  in: database)
            try await subscribe()
        }
        let phone = CKRecord(recordType: "Phone", recordID: Self.phone(device))
        phone["firstSavedAt"] = Date()
        try await Self.create(phone, in: database)
    }

    public func withdrawPhone(_ device: DeviceId) async throws {
        do {
            try await database.deleteRecord(withID: Self.phone(device))
        } catch let error as CKError where Self.staleZone.contains(error.code) {}
    }

    private static func phone(_ device: DeviceId) -> CKRecord.ID {
        CKRecord.ID(recordName: device.stringValue, zoneID: zone)
    }

    static func subscriptionNotificationInfo() -> CKSubscription.NotificationInfo {
        let info = CKSubscription.NotificationInfo()
        info.title = "Meatbox"
        info.alertBody = "New decision waiting"
        // CloudKit Production rejects notif_sound_name on a deployed _sub_trigger_sub schema;
        // MeatboxNotificationService sets NotificationSound.alert when the alert is unsilenced.
        info.shouldSendMutableContent = true
        return info
    }

    private func subscribe() async throws {
        let query = CKQuerySubscription(
            recordType: "Alert", predicate: NSPredicate(value: true),
            subscriptionID: Self.subscription, options: [.firesOnRecordCreation]
        )
        query.zoneID = Self.zone
        query.notificationInfo = Self.subscriptionNotificationInfo()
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

    public func deleted(among recordNames: [String]) async throws -> Set<String> {
        let results = try await database.records(
            for: recordNames.map { CKRecord.ID(recordName: $0, zoneID: Self.zone) },
            desiredKeys: []
        )
        return Set(results.compactMap { id, result in
            guard case let .failure(error as CKError) = result, error.code == .unknownItem
            else { return nil }
            return id.recordName
        })
    }

    /// Returns whether a phone depends on this Mac for alerts.
    public func sync(
        _ cache: InboxCache, account: AccountId, serverSendsAlerts: Bool
    ) async throws -> Bool {
        try await pull()
        let now = Date()
        let since = records.values.compactMap { $0["firstSavedAt"] as? Date }.min()
        try await deleteAlerts { since == nil || cache.settles($0, at: now) }
        guard let since else { return false }
        for request in cache.requests.values where !serverSendsAlerts {
            let name = CloudAlertPolicy.key(for: request)
            guard !announced.contains(name), let content = try CloudAlertPolicy.content(
                for: request, in: cache, account: account, since: since, now: now
            ) else { continue }
            try await Self.create(alert(content, name: name), in: database)
        }
        return !serverSendsAlerts
    }

    public func deleteAlerts(for account: AccountId) async throws {
        try await pull()
        try await deleteAlerts { $0.accountId == account }
    }

    private func deleteAlerts(where obsolete: (NotificationEvent) -> Bool) async throws {
        for record in records.values {
            guard let event = record.encryptedValues["event"] as Data?,
                  try obsolete(JSONDecoder().decode(NotificationEvent.self, from: event))
            else { continue }
            try await database.deleteRecord(withID: record.recordID)
        }
    }

    private func alert(_ content: CloudAlertContent, name: String) -> CKRecord {
        let record = CKRecord(recordType: "Alert",
                              recordID: CKRecord.ID(recordName: name, zoneID: Self.zone))
        record.encryptedValues["title"] = content.title
        record.encryptedValues["body"] = content.body
        record.encryptedValues["event"] = content.event
        return record
    }

    static func create(_ record: CKRecord, in database: CKDatabase) async throws {
        let result = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged
        )
        do { _ = try result.saveResults[record.recordID]?.get() } catch let error as CKError
            where error.code == .serverRecordChanged {}
    }

    private func pull() async throws {
        do {
            try await pullChanges()
        } catch let error as CKError where Self.staleZone.contains(error.code) {
            records = [:]
            token = nil
        }
    }

    private func pullChanges() async throws {
        while true {
            let page = try await database.recordZoneChanges(inZoneWith: Self.zone, since: token)
            for result in page.modificationResultsByID.values {
                let record = try result.get().record
                records[record.recordID.recordName] = record
                announced.insert(record.recordID.recordName)
            }
            for deletion in page.deletions {
                records[deletion.recordID.recordName] = nil
                announced.insert(deletion.recordID.recordName)
            }
            token = page.changeToken
            guard page.moreComing else { return }
        }
    }
}
