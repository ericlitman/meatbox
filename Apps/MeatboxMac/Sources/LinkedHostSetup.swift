import Foundation
import MeatboxCore

extension MacT3Integration {
    func rollout(
        _ integration: T3Integration, client: T3MCPClient, owner: HTTPInboxTransport
    ) async throws {
        stopPublisherObservers()
        hostNames = integration.names
        outcomes = integration.outcomes
        projectRule = integration.projectRule
        let account = try await owner.verifyIdentity()
        guard account.endpoint.scheme == "https" else { return }
        let migrationSeq = try await owner.sessionInfo().migrationSeq ?? 0
        for (host, publisher) in integration.publishers {
            func command(_ grant: String?) -> String {
                LinkedHostSetup.publisherCommand(
                    url: account.endpoint.absoluteString, accountId: account.id.stringValue,
                    key: account.key, environment: host, grant: grant
                )
            }
            let runner: HostProviders.Runner
            let scope: PublisherScope
            switch publisher {
            case let .unavailable(reason):
                publisherStatus[host] = .unavailable(reason)
                manualCommands[host] = command(nil)
                continue
            case let .ready(selected, projects):
                runner = selected
                scope = projects
            }
            let purpose = LinkedHostSetup.publisherPurpose(for: account, migrationSeq: migrationSeq)
            let setup = LinkedHostSetup(host: host, purpose: purpose, client: client)
            do {
                let status = try await setup.startPublisher(
                    scope: scope, command: { command($0) }, runner: runner, owner: owner
                )
                publisherStatus[host] = status
                if status == .running {
                    observePublisher(host, purpose: purpose, command: command(nil), owner: owner,
                                     account: account)
                }
            } catch {
                try Task.checkCancellation()
                publisherStatus[host] = .unavailable(.failed)
                manualCommands[host] = command(nil)
            }
        }
    }

    func updateLinkedHosts(for account: ServerAccount) async {
        guard let release = CLIRelease.current, !operating else { return }
        let scope = hostUpdateScope
        let hosts = try? await connected { client in
            try await T3Integration.environments(client)
                .filter { $0.value["access"] == .string("full-access") }.keys
                .filter { $0 != client.server.environmentId }
        }
        guard let hosts, scope == hostUpdateScope else { return }
        failedHostUpdates = failedHostUpdates.filter { hosts.contains($0.key) }
        let managed = UserDefaults.standard.string(forKey: "managedAccount")
        let remoteServer = account.endpoint.scheme == "https" && account.id.stringValue != managed
        for host in hosts where hostUpdates[host] == nil {
            let status = publisherStatus[host]
            guard status != .running, HostUpdateRecord.saved(for: host).isDue(
                appRelease: release.version, enrolledPublisher: status == .enrolled,
                probeForServer: remoteServer && (RemoteServerHosts[account.id] ?? host) == host,
                failure: failedHostUpdates[host], now: .now
            ) else { continue }
            hostUpdates[host] = Task {
                let failure: HostUpdateFailure?
                do {
                    try await connected { client in
                        try await LinkedHostSetup.update(host, to: release, account: account.id,
                                                         client: client)
                    }
                    failure = nil
                } catch {
                    failure = HostUpdateFailure(error, after: failedHostUpdates[host], now: .now)
                }
                guard !Task.isCancelled else { return }
                failedHostUpdates[host] = failure
                hostUpdates[host] = nil
            }
        }
    }

    func stopHostUpdates() {
        for task in hostUpdates.values {
            task.cancel()
        }
        hostUpdates.removeAll()
        failedHostUpdates.removeAll()
        hostUpdateScope = UUID()
    }

    func stopPublisherObservers() {
        for task in publisherObservers.values {
            task.cancel()
        }
        publisherObservers.removeAll()
        publisherStatus.removeAll()
        manualCommands.removeAll()
        hostNames.removeAll()
        outcomes.removeAll()
    }

    private func observePublisher(
        _ host: String, purpose: String, command: String, owner: HTTPInboxTransport,
        account: ServerAccount
    ) {
        publisherObservers[host] = Task {
            do {
                try await connected { client in
                    let setup = LinkedHostSetup(host: host, purpose: purpose, client: client)
                    try await setup.waitForPublisher(owner: owner)
                }
                try Task.checkCancellation()
                publisherStatus[host] = .enrolled
            } catch {
                guard !Task.isCancelled else { return }
                publisherStatus[host] = .incomplete
                manualCommands[host] = command
            }
            publisherObservers[host] = nil
            if publisherStatus[host] == .enrolled {
                await updateLinkedHosts(for: account)
            }
        }
    }
}
