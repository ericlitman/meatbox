import MeatboxCore
import UIKit

@MainActor
final class IOSNotificationController: NotificationController {
    private static var environment: PushEnvironment {
        provisionedEnvironment() ?? unsignedEnvironment
    }

    private static func provisionedEnvironment() -> PushEnvironment? {
        guard let file = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let profile = try? Data(contentsOf: file),
              let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8),
                                      in: start.lowerBound ..< profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: profile[start.lowerBound ..< end.upperBound], format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let value = entitlements["aps-environment"] as? String
        else { return nil }
        return PushEnvironment(apsEnvironment: value)
    }

    #if DEBUG
        private static let unsignedEnvironment = PushEnvironment.sandbox
    #else
        private static let unsignedEnvironment = PushEnvironment.production
    #endif

    init?(
        client: AppleNotificationCenter, transport: any PushInboxTransport, deviceId: DeviceId,
        app: IOSAppCoordinator,
        transportFor: @escaping @MainActor (AccountId) -> (any PushInboxTransport)?
    ) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let store = app.inbox
        let probes = CardReadinessProbes.app(summaries: app.summaries, attachments: app.attachments)
        super.init(transport: transport, center: client, deviceId: deviceId,
                   platform: .ios, environment: Self.environment,
                   foreground: { UIApplication.shared.applicationState == .active },
                   transportFor: transportFor,
                   store: store, refreshInbox: { [weak app, weak store] event in
                       guard let app, let store, app.inbox === store else { return false }
                       return await app.refresh(for: event)
                   }, readiness: CardReadinessCoordinator(probes: probes))
        let backgroundEvents = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.protectedDataWillBecomeUnavailableNotification,
        ]
        for name in backgroundEvents {
            NotificationCenter.default.addObserver(
                self, selector: #selector(background(_:)), name: name, object: nil
            )
        }
    }

    @objc private func background(_: Notification) {
        Task { await suspendReview() }
    }
}

extension IOSAppCoordinator {
    func startLiveSync() {
        let foreground = UIApplication.shared.connectedScenes.contains {
            $0.activationState == .foregroundActive
        }
        guard !starting, activations == 0, foreground,
              demo == nil, !openingSample, liveSync == nil, let inbox,
              let transport = sessions.transport else { return }
        liveSync = LiveSyncSession(
            store: inbox, transport: transport,
            notifications: notifications,
            refresh: { [weak self, weak inbox] in
                guard let self, let inbox, self.inbox === inbox else { return false }
                return await refresh()
            }
        )
        liveSync?.start()
    }

    @discardableResult
    func stopLiveSync() -> Task<Void, Never>? {
        defer { liveSync = nil }
        return liveSync?.stop()
    }

    func resignLiveSync() {
        guard let release = stopLiveSync() else { return }
        var background = UIBackgroundTaskIdentifier.invalid
        @MainActor func finish() {
            guard background != .invalid else { return }
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask {
            release.cancel()
            finish()
        }
        Task {
            await release.value
            finish()
        }
    }
}
