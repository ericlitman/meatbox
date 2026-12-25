import MeatboxCore
import UIKit

extension IOSAppCoordinator {
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard storageError == nil, demo == nil, !openingSample, !joining else { return .noData }
        let event = NotificationEvent(userInfo: userInfo)
        let wake = Task { inbox == nil ? await syncClosedInbox() : await syncInbox(for: event) }
        backgroundWakes.insert(wake)
        var background = UIBackgroundTaskIdentifier.invalid
        @MainActor func finish() {
            guard background != .invalid else { return }
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask {
            wake.cancel()
            finish()
        }
        let result = await wake.value
        backgroundWakes.remove(wake)
        finish()
        return result
    }

    func stopSyncing() {
        stopLiveSync()
        for wake in backgroundWakes {
            wake.cancel()
        }
        backgroundWakes.removeAll()
    }

    private func syncInbox(for event: NotificationEvent?) async -> UIBackgroundFetchResult {
        let current = event.flatMap { $0.accountId == accountId ? $0 : nil }
        guard await refresh(for: current) else { return .failed }
        if UIApplication.shared.applicationState != .active {
            await inbox?.waitForEarlyBriefs()
        }
        return .newData
    }

    private func syncClosedInbox() async -> UIBackgroundFetchResult {
        guard let storage, let credentials else { return .noData }
        let sync = BackgroundNotificationSync(
            center: alerts,
            storage: { storage },
            credentials: { _ in credentials },
            transport: { saved, account, keys in
                try HTTPInboxTransport(endpoint: saved.endpoint, account: account,
                                       publicKeyEd25519: saved.key, credentials: keys)
            },
            shouldCommit: { [weak self] saved in
                self?.inbox == nil || self?.accountId == saved
            }
        )
        switch await sync.run() {
        case .newData: return .newData
        case .noData: return .noData
        case .failed: return .failed
        }
    }
}
