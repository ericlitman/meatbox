import Foundation
import Observation
import os
@preconcurrency import UserNotifications

@MainActor @Observable
public final class CloudAlertController {
    @ObservationIgnored private let alerts = CloudKitAlerts()
    @ObservationIgnored private let register: @MainActor () -> Void
    @ObservationIgnored private var registered = false
    public private(set) var availability = CloudAlertAvailability.notConfigured

    public init(register: @escaping @MainActor () -> Void) {
        self.register = register
    }

    public func activate() async {
        guard let alerts else { return }
        guard await alerts.available() else {
            availability = .unavailable
            return
        }
        let center = UNUserNotificationCenter.current()
        let allowed = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        if allowed == true, !registered {
            register()
            do {
                try await alerts.registerPhone()
                registered = true
            } catch {
                CloudKitAlerts.log.error("Registering for alerts failed: \(error)")
            }
        }
        availability = registered ? .available : .failed
        guard let settled = try? await alerts.settledRecordNames(), !settled.isEmpty
        else { return }
        let delivered = await center.deliveredNotifications()
        center.removeDeliveredNotifications(withIdentifiers: delivered.filter {
            CloudKitAlerts.recordName(from: $0.request.content.userInfo)
                .map(settled.contains) ?? false
        }.map(\.request.identifier))
    }
}
