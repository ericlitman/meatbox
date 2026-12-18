import Foundation
import MeatboxCore

extension MacT3Integration {
    func rollout(
        _ integration: T3Integration, client: T3MCPClient, owner: HTTPInboxTransport
    ) async throws {
        stopPublisherObservers()
        let account = try await owner.verifyIdentity()
        guard account.endpoint.scheme == "https" else { return }
        let migrationSeq = try await owner.sessionInfo().migrationSeq ?? 0
        for (host, publisher) in integration.publishers {
            let command = SetupServerView.installer + " publisher --url " +
                LinkedHostSetup.quote(account.endpoint.absoluteString) + " --account-id " +
                LinkedHostSetup.quote(account.id.stringValue) + " --key=" +
                LinkedHostSetup.quote(account.key) + " --environment-id " +
                LinkedHostSetup.quote(host)
            manualCommands[host] = command
            let provider: JSONValue
            switch publisher {
            case let .unavailable(reason):
                publisherStatus[host] = "Publisher setup · \(reason.rawValue)"
                continue
            case let .ready(instance):
                provider = instance
            }
            let purpose = LinkedHostSetup.publisherPurpose(for: account, migrationSeq: migrationSeq)
            let setup = LinkedHostSetup(host: host, purpose: purpose, client: client)
            do {
                let receipt = try await setup.launch(command, output: LinkedHostSetup.schema([
                    "enrolled": "boolean", "environmentId": "string", "purpose": "string",
                ]), provider: provider)
                publisherStatus[host] = "Publisher setup · compare the code in T3 Code"
                observePublisher(host, purpose: setup.purpose, receipt: receipt)
            } catch {
                try Task.checkCancellation()
                publisherStatus[host] = "Publisher setup unavailable"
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
    }

    private func observePublisher(
        _ host: String, purpose: String, receipt: LinkedHostSetup.Receipt
    ) {
        publisherObservers[host] = Task {
            do {
                try await connected { client in
                    let setup = LinkedHostSetup(host: host, purpose: purpose, client: client)
                    try await setup.waitForPublisher(receipt)
                }
                try Task.checkCancellation()
                publisherStatus[host] = "Publisher enrolled"
                manualCommands[host] = nil
            } catch {
                guard !Task.isCancelled else { return }
                publisherStatus[host] = "Publisher setup incomplete"
            }
            publisherObservers[host] = nil
        }
    }
}
