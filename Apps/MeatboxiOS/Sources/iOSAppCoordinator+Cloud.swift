import Foundation
import MeatboxCore

extension IOSAppCoordinator {
    func launched(from tap: NotificationEvent) {
        guard notifications == nil else { return }
        launchTap = tap
    }

    func openLaunchTap() async {
        if let tap = launchTap, let notifications {
            launchTap = nil
            await notifications.tapped(tap)
        } else if inbox != nil {
            await refresh()
        }
    }

    func restore(for url: URL?) async throws {
        guard starting, inbox == nil, try !loadDemoFixtures() else { return }
        let target = url.flatMap { try? InboxActionController.parseRequestLink($0) }
        if let current = accounts.first {
            if !accounts.contains(where: { $0.id == target?.accountId }) {
                try await activate(current)
            }
        } else if let target {
            try await enterCloudInbox(for: target.accountId)
        } else if url == nil {
            var failure: (any Error)?
            do { try await discover([]) } catch { failure = error }
            try Task.checkCancellation()
            try await enterCloudInbox(for: launchTap?.accountId)
            if inbox == nil, let failure {
                throw failure
            }
        }
    }
}

extension IOSAppCoordinator {
    var allAccounts: [InboxAccount] {
        accounts + cloudAccounts.filter { cloud in !accounts.contains { $0.id == cloud.id } }
    }

    var isUsingCloudTransport: Bool {
        sessions?.activeTransport is CloudInboxTransport
    }

    var awaitsCloudInbox: Bool {
        !starting && acceptsCloudInbox
    }

    private var acceptsCloudInbox: Bool {
        cloudInbox != nil && storageError == nil && accounts.isEmpty && inbox == nil && !pairing
            && !pairingFormInUse && !joining && !openingSample
    }

    func openCloudInbox() async {
        guard accounts.isEmpty else { return }
        do { try await cloudInbox?.open() } catch {
            CloudKitAlerts.log.error("Opening the iCloud inbox failed: \(error)")
        }
    }

    func awaitCloudInbox() async {
        guard awaitsCloudInbox else { return }
        await openCloudInbox()
        while awaitsCloudInbox, !Task.isCancelled {
            await Task {
                try? await enterCloudInbox(for: launchTap?.accountId)
                await openLaunchTap()
            }.value
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func enterCloudInbox(for id: AccountId?) async throws {
        guard acceptsCloudInbox else { return }
        await discoverCloudAccounts()
        guard acceptsCloudInbox, let account = cloudAccounts.first(where: { $0.id == id })
            ?? cloudAccounts.first else { return }
        _ = try await switchAccount(account)
    }

    func withdrawRelayedAnswers() async {
        for key in inbox?.cache.relayed ?? [] {
            try? await cloudInbox?.forget(key)
        }
    }

    private func discoverCloudAccounts() async {
        do {
            guard let found = try await cloudInbox?.accounts() else { return }
            let known = cloudAccounts.compactMap { saved in found.first { $0.id == saved.id } }
            cloudAccounts = known + found.filter { account in
                !known.contains { $0.id == account.id }
            }
            try storage?.saveCloudAccounts(cloudAccounts)
        } catch {
            CloudKitAlerts.log.error("Finding iCloud inboxes failed: \(error)")
        }
    }
}
