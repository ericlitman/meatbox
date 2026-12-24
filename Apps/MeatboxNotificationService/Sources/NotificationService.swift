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
        activate(delivery)
        let event = NotificationEvent(userInfo: request.content.userInfo)
        delivery.start { limit in
            await NotificationServiceProcessor().process(event, delivery: delivery, until: limit)
        }
    }

    private func deliver(
        _ name: String, _ request: UNNotificationRequest,
        contentHandler: @escaping @Sendable (UNNotificationContent) -> Void
    ) {
        let title = request.content.title
        let body = request.content.body
        let bestAttempt = NotificationServiceProcessor.cloudAlertFallback(
            title: title, body: body
        )
        let delivery = NotificationServiceDelivery(bestAttempt: bestAttempt) { delivered in
            let content = request.content.mutableCopy() as? UNMutableNotificationContent
                ?? UNMutableNotificationContent()
            content.userInfo = request.content.userInfo
            if case let .replacement(result) = delivered {
                content.title = result.title
                content.body = result.body
                if let event = result.event {
                    let parsed = try? JSONSerialization.jsonObject(with: event)
                    content.userInfo.merge(parsed as? [String: Any] ?? [:]) { $1 }
                }
                content.sound = result.keepSound
                    ? UNNotificationSound(named: UNNotificationSoundName(NotificationSound.alert))
                    : nil
            }
            contentHandler(content)
        }
        activate(delivery)
        delivery.start { _ in
            await NotificationServiceProcessor().processCloudAlert(
                fallbackTitle: title, fallbackBody: body, delivery: delivery
            ) {
                try await CloudKitAlerts()?.content(for: name)
            }
        }
    }

    private func activate(_ delivery: NotificationServiceDelivery) {
        let previous = active.withLock {
            let previous = $0
            $0 = delivery
            return previous
        }
        previous?.expire()
    }

    override func serviceExtensionTimeWillExpire() {
        active.withLock { $0 }?.expire()
    }
}
