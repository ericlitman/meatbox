import MeatboxCore
import os
@preconcurrency import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let active = OSAllocatedUnfairLock<NotificationServiceDelivery?>(initialState: nil)

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping @Sendable (UNNotificationContent) -> Void
    ) {
        if let name = CloudKitAlerts.recordName(from: request.content.userInfo) {
            deliver(name, request, contentHandler: contentHandler)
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

    private func deliver(
        _ name: String, _ request: UNNotificationRequest,
        contentHandler: @escaping @Sendable (UNNotificationContent) -> Void
    ) {
        nonisolated(unsafe) let original = request.content
        Task {
            let content = original.mutableCopy() as? UNMutableNotificationContent
                ?? UNMutableNotificationContent()
            var alert: CloudAlertContent?
            var deleted = false
            do { alert = try await CloudKitAlerts()?.content(for: name) } catch {
                CloudKitAlerts.log.error("Reading an alert failed: \(error)")
                if CloudKitAlerts.isDeleted(error) {
                    deleted = true
                    content.body = "No longer active"
                    content.sound = nil
                }
            }
            if let alert {
                content.title = alert.title
                content.body = alert.body
                let event = try? JSONSerialization.jsonObject(with: alert.event)
                content.userInfo.merge(event as? [String: Any] ?? [:]) { $1 }
            }
            if deleted {
                content.sound = nil
            } else {
                let silenced = await NotificationServiceProcessor().silences(alert)
                content.sound = silenced ? nil : .default
            }
            contentHandler(content)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        active.withLock { $0 }?.expire()
    }
}
