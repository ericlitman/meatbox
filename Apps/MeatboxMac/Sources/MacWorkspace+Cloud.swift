import AppKit
import MeatboxCore
import ServiceManagement

extension MacWorkspace {
    func startCloudBridge() {
        cloudBridge?.cancel()
        guard cloudInbox != nil else { return }
        cloudBridge = Task { [weak self] in
            while !Task.isCancelled {
                let pass = self?.updateCloud { [weak self] in
                    try await self?.runCloudBridgePass()
                }
                await withTaskCancellationHandler {
                    await pass?.value
                } onCancel: {
                    pass?.cancel()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func runCloudBridgePass() async throws {
        try await deleteOwedCloudInboxes()
        guard let store, let current, let transport else { return }
        try await serveCloudInbox(from: store, for: current, over: transport)
    }

    func recordOwedCloudInboxes(removing removed: [AccountId], keeping kept: [AccountId]) {
        owedCloudInboxes = (owedCloudInboxes + removed.map(\.stringValue)).filter { id in
            !kept.contains { $0.stringValue == id }
        }
    }

    private var owedCloudInboxes: [String] {
        get { UserDefaults.standard.stringArray(forKey: "owedCloudInboxDeletions") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "owedCloudInboxDeletions") }
    }

    private func deleteOwedCloudInboxes() async throws {
        while let id = owedCloudInboxes.first {
            try await cloudInbox?.deleteAccount(AccountId(id))
            owedCloudInboxes.removeAll { $0 == id }
        }
    }

    func updateCloud(
        from store: InboxStore, for account: SavedAccount, over transport: HTTPInboxTransport
    ) {
        let published = updateCloud { [self] in
            try await serveCloudInbox(from: store, for: account, over: transport)
        }
        updateCloud { [self] in
            try await syncCloudAlerts(from: store, for: account.id, over: transport)
            if await published.value {
                cloudStorageIsFull = false
            }
        }
    }

    @discardableResult
    func updateCloud(
        _ update: @escaping @MainActor () async throws -> Void
    ) -> Task<Bool, Never> {
        let next = Task { [cloudSync] in
            _ = await cloudSync?.value
            do {
                try await update()
                return true
            } catch {
                CloudKitAlerts.log.error("Updating iCloud failed: \(error)")
                reportFullCloudStorage(error)
                return false
            }
        }
        cloudSync = next
        return next
    }

    private func reportFullCloudStorage(_ error: any Error) {
        guard CloudKitAlerts.storageIsFull(error), !cloudStorageIsFull else { return }
        cloudStorageIsFull = true
        message = "iCloud is full. Your iPhone won’t get alerts."
    }

    private func serveCloudInbox(
        from store: InboxStore, for account: SavedAccount, over transport: HTTPInboxTransport
    ) async throws {
        let served = try await cloudInbox?.serve(account, cache: store.cache, refresh: {
            try await store.refresh()
            return await store.cache
        }, submit: { try await transport.submit($0) })
        CloudKitAlerts.log.info("Checked iCloud for answers")
        if served == true {
            try openAtLogin()
        }
    }

    /// CloudKit sends the iPhone's alerts to every Mac that takes remote notifications.
    private func takeRemoteNotifications(_ taken: Bool) {
        let app = NSApplication.shared
        guard notifications?.state.registration == .registered,
              app.isRegisteredForRemoteNotifications != taken else { return }
        if taken {
            app.registerForRemoteNotifications()
        } else {
            app.unregisterForRemoteNotifications()
        }
    }

    private func syncCloudAlerts(
        from store: InboxStore, for account: AccountId, over transport: HTTPInboxTransport
    ) async throws {
        guard let cloudAlerts else { return }
        let serverSendsAlerts = try await transport.notificationStatus().pushAvailable
        takeRemoteNotifications(serverSendsAlerts)
        guard try await cloudAlerts.sync(store.cache, account: account,
                                         serverSendsAlerts: serverSendsAlerts) else { return }
        try openAtLogin()
    }

    private func openAtLogin() throws {
        guard !UserDefaults.standard.bool(forKey: "openedAtLoginForAlerts") else { return }
        try SMAppService.mainApp.register()
        UserDefaults.standard.set(true, forKey: "openedAtLoginForAlerts")
    }
}
