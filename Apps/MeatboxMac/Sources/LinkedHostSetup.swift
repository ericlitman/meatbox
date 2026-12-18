import CryptoKit
import Foundation
import MeatboxCore

@MainActor
struct LinkedHostSetup {
    let host: String
    let purpose: String
    let client: T3MCPClient

    struct Receipt: Codable {
        var request = UUID().uuidString
        var generation: UUID?
        var thread: String?
        var run: String?
    }

    var key: String {
        "setup.\(purpose).\(host)"
    }

    func load() throws -> Receipt {
        if let data = UserDefaults.standard.data(forKey: key) {
            return try JSONDecoder().decode(Receipt.self, from: data)
        }
        let receipt = Receipt(generation: client.generation)
        try save(receipt)
        return receipt
    }

    private func save(_ receipt: Receipt) throws {
        try UserDefaults.standard.set(JSONEncoder().encode(receipt), forKey: key)
    }

    func retry(in thread: String) throws {
        let previous = try load()
        guard previous.thread == thread, previous.run != nil else { throw T3Error.mismatch }
        try save(Receipt(generation: client.generation, thread: thread))
    }

    static func schema(_ fields: [String: String], claim: Bool = false) -> JSONValue {
        var properties = fields.mapValues { JSONValue.object(["type": .string($0)]) }
        if claim {
            properties["claim"] = schema([
                "accountId": "string", "publicKeyEd25519": "string", "publicUrl": "string",
                "installationId": "string", "proposalId": "string", "claimPublicKey": "string",
                "expiresAt": "integer",
            ])
        }
        return .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object(properties),
            "required": .array(properties.keys.sorted().map { .string($0) }),
        ])
    }

    func launch(
        _ command: String, output: JSONValue, provider: JSONValue? = nil, thread: String? = nil
    ) async throws -> Receipt {
        var receipt = try load()
        if receipt.thread != nil, receipt.run != nil {
            return receipt
        }
        guard client.generation == receipt.generation else { throw T3Error.reconnect }
        var args: [String: JSONValue] = [
            "environmentId": .string(host), "clientRequestId": .string(receipt.request),
            "outputSchema": output, "message": .string("""
            Run only this command. Never read credentials, settings, or the environment.
            Return the final public JSON object through t3_submit_output.
            Show any public comparison code in this thread as soon as the command emits it.
            Never approve a pairing request or claim a server yourself.
            \(command)
            """),
        ]
        if let thread {
            args["threadId"] = .string(thread)
        } else {
            guard let instance = provider?["providerInstanceId"]?.string,
                  case let .array(models)? = provider?["models"],
                  let model = models.first?["id"] else { throw T3Error.absent }
            args["modelSelection"] = .object(["instanceId": .string(instance), "model": model])
            args["scratch"] = .bool(true)
            args["title"] = .string("Set up Meatbox")
        }
        let result = try await client.call(thread == nil ? "t3_thread_launch" : "t3_thread_send",
                                           args)
        receipt.thread = result["threadId"]?.string
        receipt.run = result["runId"]?.string
        guard receipt.thread != nil, receipt.run != nil,
              thread == nil || thread == receipt.thread else { throw T3Error.invalidResponse }
        try save(receipt)
        return receipt
    }

    func wait(_ receipt: Receipt) async throws -> JSONValue {
        guard let thread = receipt.thread, let run = receipt.run else {
            throw T3Error.invalidResponse
        }
        while !Task.isCancelled {
            let result = try await client.call("t3_thread_wait", [
                "environmentId": .string(host), "threadId": .string(thread),
                "runId": .string(run), "timeoutMs": .number(30000), "untilOutput": .bool(true),
            ])
            guard result["threadId"] == .string(thread), result["runId"] == .string(run)
            else { throw T3Error.mismatch }
            if let output = result["output"] {
                return output
            }
            if result["timedOut"] != .bool(true) {
                throw T3Error.invalidResponse
            }
        }
        throw CancellationError()
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension MacT3Integration {
    func rollout(
        _ integration: T3Integration, client: T3MCPClient, owner: HTTPInboxTransport
    ) async throws {
        stopPublisherObservers()
        let account = try await owner.verifyIdentity()
        guard account.endpoint.scheme == "https" else { return }
        for (host, outcome) in integration.outcomes where host != client.server.environmentId {
            let command = SetupServerView.installer + " publisher --url " +
                LinkedHostSetup.quote(account.endpoint.absoluteString) + " --account-id " +
                LinkedHostSetup.quote(account.id.stringValue) + " --key=" +
                LinkedHostSetup.quote(account.key) + " --environment-id " +
                LinkedHostSetup.quote(host)
            manualCommands[host] = command
            guard outcome == .configured else {
                publisherStatus[host] = outcome.rawValue
                continue
            }
            guard let provider = integration.publishers[host] else {
                publisherStatus[host] = "HTTP MCP"
                manualCommands[host] = nil
                continue
            }
            let setup = LinkedHostSetup(host: host,
                                        purpose: "publisher.\(account.id.stringValue)",
                                        client: client)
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
                let output = try await connected { client in
                    let setup = LinkedHostSetup(host: host, purpose: purpose, client: client)
                    return try await setup.wait(receipt)
                }
                try Task.checkCancellation()
                guard output["environmentId"] == .string(host),
                      output["purpose"] == .string("publisher"),
                      output["enrolled"] == .bool(true) else { throw T3Error.mismatch }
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
