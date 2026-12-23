import CloudKit
import MeatboxCore
import os
@preconcurrency import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let active = OSAllocatedUnfairLock<NotificationServiceDelivery?>(initialState: nil)

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping @Sendable (UNNotificationContent) -> Void
    ) {
        if let recordName = Self.cloudAlertRecordName(from: request) {
            receiveCloudAlert(request, recordName: recordName, contentHandler: contentHandler)
            return
        }
        let delivery = NotificationServiceDelivery { delivered in
            guard case let .replacement(result) = delivered else {
                contentHandler(request.content)
                return
            }
            let content = request.content.mutableCopy() as? UNMutableNotificationContent
                ?? UNMutableNotificationContent()
            content.userInfo = request.content.userInfo
            content.title = result.title
            content.body = result.body
            content.badge = result.badge.map(NSNumber.init(value:))
            if !result.keepSound {
                content.sound = nil
            }
            contentHandler(content)
        }
        let previous = active.withLock {
            let previous = $0
            $0 = delivery
            return previous
        }
        previous?.expire()
        let event = NotificationEvent(userInfo: request.content.userInfo)
        delivery.start { limit in
            await NotificationServiceProcessor().process(event, delivery: delivery, until: limit)
        }
    }

    private func receiveCloudAlert(
        _ request: UNNotificationRequest, recordName: String,
        contentHandler: @escaping @Sendable (UNNotificationContent) -> Void
    ) {
        let content = request.content.mutableCopy() as? UNMutableNotificationContent
            ?? UNMutableNotificationContent()
        let lock = active
        Task {
            await Self.load(content, recordName)
            Self.startDelivery(content, contentHandler: contentHandler, lock: lock)
        }
    }

    private static func cloudAlertRecordName(from request: UNNotificationRequest) -> String? {
        guard let notification = CKNotification(fromRemoteNotificationDictionary: request.content
            .userInfo)
            as? CKQueryNotification,
            notification.subscriptionID == "ios-alert-query"
        else { return nil }
        return notification.recordID?.recordName
    }

    private static func load(_ content: UNMutableNotificationContent, _ recordName: String) async {
        guard let payload = await CloudKitAlertStore()?.payload(for: recordName),
              let data = try? JSONEncoder().encode(payload.event),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            content.title = "Meatbox"
            content.body = "Open Meatbox to check for updates."
            content.sound = nil
            return
        }
        var userInfo = content.userInfo
        values.forEach { userInfo[$0.key] = $0.value }
        content.userInfo = userInfo
        content.title = payload.title
        content.body = payload.body
    }

    private static func startDelivery(
        _ content: UNMutableNotificationContent,
        contentHandler: @escaping @Sendable (UNNotificationContent) -> Void,
        lock: OSAllocatedUnfairLock<NotificationServiceDelivery?>
    ) {
        let delivery = NotificationServiceDelivery { delivered in
            guard case let .replacement(result) = delivered else {
                contentHandler(content)
                return
            }
            content.title = result.title
            content.body = result.body
            content.badge = result.badge.map(NSNumber.init(value:))
            if !result.keepSound {
                content.sound = nil
            }
            contentHandler(content)
        }
        let previous = lock.withLock {
            let previous = $0
            $0 = delivery
            return previous
        }
        previous?.expire()
        let event = NotificationEvent(userInfo: content.userInfo)
        delivery.start { limit in
            await NotificationServiceProcessor().process(event, delivery: delivery, until: limit)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        active.withLock { $0 }?.expire()
    }
}
