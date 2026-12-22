import MeatboxCore
import os
@preconcurrency import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let active = OSAllocatedUnfairLock<NotificationServiceDelivery?>(initialState: nil)

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping @Sendable (UNNotificationContent) -> Void
    ) {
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

    override func serviceExtensionTimeWillExpire() {
        active.withLock { $0 }?.expire()
    }
}
