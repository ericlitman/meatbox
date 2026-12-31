import MeatboxCore
import os
import UIKit

extension IOSAppCoordinator {
    @discardableResult
    func ensureStorage() -> Bool {
        if storage != nil {
            return true
        }
        guard storageError == nil else { return false }
        do {
            let raw = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier")
            let resolved = try AppGroupStorage.resolve(
                declaredGroup: AppGroupStorage.declaredIdentifier(from: raw),
                containerURL: FileManager.default
                    .containerURL(forSecurityApplicationGroupIdentifier:),
                legacyRoot: .applicationSupportDirectory, allowMigration: true
            )
            accounts = try resolved.loadAccounts()
            cloudAccounts = (try? resolved.loadCloudAccounts()) ?? []
            storage = resolved
            storageError = nil
            try? EnrollmentKeychain.migrateAll()
            let credentials = KeychainCredentialStore(root: resolved.root)
            self.credentials = credentials
            enrollment = OwnerEnrollment(root: resolved.root)
            sessions = AccountSessionManager(root: resolved.root, credentials: credentials)
            return true
        } catch is SharedFileLockError {
            return false
        } catch {
            storage = nil
            storageError = error.localizedDescription
            accounts = []
            credentials = nil
            enrollment = nil
            sessions = nil
            starting = false
            self.error = error.localizedDescription
            return false
        }
    }

    func prepareForForeground() {
        IOSBackgroundWriteGuard.rearm()
        let recovered = storage == nil && storageError == nil && ensureStorage()
        guard recovered || deferredOpen else { return }
        deferredOpen = false
        let link = queuedLink
        queuedLink = nil
        open(link)
    }

    func resignPendingDrafts() {
        guard let inbox else { return }
        let flushRef = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        guard let background = IOSBackgroundWriteGuard.beginTask(
            named: "MeatboxFlushDrafts",
            onExpire: { flushRef.withLock { $0 }?.cancel() }
        ) else { return }
        let flush = Task {
            await inbox.flushPendingDrafts()
            background.end()
        }
        flushRef.withLock { $0 = flush }
    }

    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard storageError == nil, demo == nil, !openingSample, !joining else { return .noData }
        let wakeRef = OSAllocatedUnfairLock<Task<
            UIBackgroundFetchResult,
            Never
        >?>(initialState: nil)
        guard let background = IOSBackgroundWriteGuard.beginTask(
            named: "MeatboxRemoteNotification",
            onExpire: { wakeRef.withLock { $0 }?.cancel() }
        ) else {
            return .failed
        }
        defer { background.end() }
        IOSBackgroundWriteGuard.rearm()
        ensureStorage()
        guard storageError == nil, storage != nil else { return .failed }
        let event = NotificationEvent(userInfo: userInfo)
        let wake = Task { inbox == nil ? await syncClosedInbox() : await syncInbox(for: event) }
        wakeRef.withLock { $0 = wake }
        backgroundWakes.insert(wake)
        let result = await wake.value
        backgroundWakes.remove(wake)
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
