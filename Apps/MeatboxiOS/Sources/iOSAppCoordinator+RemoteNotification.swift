import MeatboxCore
import UIKit

extension IOSAppCoordinator {
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard storageError == nil, demo == nil, !openingSample, !joining else { return .noData }
        if inbox != nil {
            let event = NotificationEvent(userInfo: userInfo).flatMap {
                $0.accountId == accountId ? $0 : nil
            }
            return await refresh(for: event) ? .newData : .failed
        }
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
