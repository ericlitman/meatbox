import Foundation
import MeatboxCore

extension MacT3Integration {
    func rollout(
        _ integration: T3Integration, client: T3MCPClient, owner: HTTPInboxTransport
    ) async throws {
        stopPublisherObservers()
        hostNames = integration.names
        let account = try await owner.verifyIdentity()
        guard account.endpoint.scheme == "https" else { return }
        let migrationSeq = try await owner.sessionInfo().migrationSeq ?? 0
        for (host, publisher) in integration.publishers {
            let command = LinkedHostSetup.publisherCommand(
                url: account.endpoint.absoluteString, accountId: account.id.stringValue,
                key: account.key, environment: host
            )
            let runner: HostProviders.Runner
            switch publisher {
            case let .unavailable(reason):
                publisherStatus[host] = "Publisher setup · \(reason.rawValue)"
                manualCommands[host] = command
                continue
            case let .ready(selected):
                runner = selected
            }
            let purpose = LinkedHostSetup.publisherPurpose(for: account, migrationSeq: migrationSeq)
            let setup = LinkedHostSetup(host: host, purpose: purpose, client: client)
            do {
                let rollout = try await setup.startPublisher(command, runner: runner, owner: owner)
                switch rollout {
                case .outdatedServer:
                    publisherStatus[host] = "Publisher setup · update the Meatbox server"
                case .enrolled:
                    publisherStatus[host] = "Publisher enrolled"
                case .running:
                    publisherStatus[host] = "Publisher setup · compare the code in T3 Code"
                    observePublisher(host, purpose: purpose, command: command, owner: owner)
                }
            } catch {
                try Task.checkCancellation()
                publisherStatus[host] = "Publisher setup unavailable"
                manualCommands[host] = command
            }
        }
    }

    func stopPublisherObservers() {
        for task in publisherObservers.values {
            task.cancel()
        }
        publisherObservers.removeAll()
        publisherStatus.removeAll()
        manualCommands.removeAll()
        hostNames.removeAll()
    }

    private func observePublisher(
        _ host: String, purpose: String, command: String, owner: HTTPInboxTransport
    ) {
        publisherObservers[host] = Task {
            do {
                try await connected { client in
                    let setup = LinkedHostSetup(host: host, purpose: purpose, client: client)
                    try await setup.waitForPublisher(owner: owner)
                }
                try Task.checkCancellation()
                publisherStatus[host] = "Publisher enrolled"
            } catch {
                guard !Task.isCancelled else { return }
                publisherStatus[host] = "Publisher setup incomplete"
                manualCommands[host] = command
            }
            publisherObservers[host] = nil
        }
    }
}
