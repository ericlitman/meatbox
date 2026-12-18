#if os(macOS)
    import Foundation

    @MainActor
    public struct LinkedHostSetup {
        let host: String
        public let purpose: String
        let client: T3MCPClient

        public init(host: String, purpose: String, client: T3MCPClient) {
            self.host = host
            self.purpose = purpose
            self.client = client
        }

        public struct Receipt: Codable, Sendable {
            public fileprivate(set) var request = UUID().uuidString
            var generation: UUID?
            public fileprivate(set) var thread: String?
            var run: String?
            var inspected: Bool?

            var title: String {
                "Set up Meatbox · \(request)"
            }
        }

        var key: String {
            "setup.\(purpose).\(host)"
        }

        public static func publisherPurpose(
            for account: ServerAccount, migrationSeq: UInt64
        ) -> String {
            "publisher.\(account.id.stringValue).\(migrationSeq).\(account.endpoint.absoluteString)"
        }

        public static func finishInstallation(on host: String) {
            UserDefaults.standard.removeObject(forKey: "setup.inspect.\(host)")
            UserDefaults.standard.removeObject(forKey: "setup.server.\(host)")
        }

        public static func beginInstallation(on host: String) throws {
            let defaults = UserDefaults.standard
            guard let data = defaults.data(forKey: "setup.inspect.\(host)") else {
                finishInstallation(on: host)
                return
            }
            let receipt = try JSONDecoder().decode(Receipt.self, from: data)
            if receipt.inspected == true, defaults.data(forKey: "setup.server.\(host)") == nil {
                finishInstallation(on: host)
            }
        }

        private func saved() throws -> Receipt? {
            try UserDefaults.standard.data(forKey: key).map {
                try JSONDecoder().decode(Receipt.self, from: $0)
            }
        }

        func load() throws -> Receipt {
            if let receipt = try saved() {
                return receipt
            }
            let receipt = Receipt(generation: client.generation)
            try save(receipt)
            return receipt
        }

        private func save(_ receipt: Receipt) throws {
            try UserDefaults.standard.set(JSONEncoder().encode(receipt), forKey: key)
        }

        public func retry(in thread: String) throws {
            guard let previous = try saved(), previous.thread == thread,
                  previous.run != nil else { throw T3Error.mismatch }
            try save(Receipt(generation: client.generation, thread: thread))
        }

        public static func schema(_ fields: [String: String], claim: Bool = false) -> JSONValue {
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

        private func recover(_ receipt: Receipt, thread: String?) async throws -> Receipt {
            var recovered = receipt
            recovered.generation = client.generation
            if let thread {
                var args = ["environmentId": JSONValue.string(host), "threadId": .string(thread)]
                while true {
                    let page = try await client.call("t3_thread_read", args)
                    if let item = try page.items("items").first(where: {
                        $0["text"]?.string?.hasPrefix(receipt.title + "\n") == true
                    }) {
                        recovered.thread = thread
                        recovered.run = try item.required("runId")
                        return recovered
                    }
                    guard page["hasMore"] == .bool(true) else { break }
                    guard case let .number(cursor)? = page["earlierPosition"] else {
                        throw T3Error.incompleteScan
                    }
                    args["beforePosition"] = .number(cursor)
                }
            } else {
                let page = try await client.call("t3_thread_list", [
                    "environmentId": .string(host), "allProjects": .bool(true),
                    "titleContains": .string(receipt.request),
                ])
                if let item = try page.items("threads").first(where: {
                    $0["title"] == .string(receipt.title)
                }) {
                    recovered.thread = try item.required("threadId")
                    recovered.run = try item.required("latestRunId")
                    return recovered
                }
            }
            return Receipt(generation: client.generation)
        }

        public func launch(
            _ command: String, output: JSONValue, provider: JSONValue? = nil, thread: String? = nil
        ) async throws -> Receipt {
            var receipt = try load()
            if receipt.run == nil, client.generation != receipt.generation {
                receipt = try await recover(receipt, thread: thread)
                try save(receipt)
            }
            if receipt.thread != nil, receipt.run != nil {
                guard thread == nil || receipt.thread == thread else { throw T3Error.mismatch }
                return receipt
            }
            var args: [String: JSONValue] = [
                "environmentId": .string(host), "clientRequestId": .string(receipt.request),
                "outputSchema": output, "message": .string("""
                \(receipt.title)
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
                args["title"] = .string(receipt.title)
            }
            let result = try await client.call(
                thread == nil ? "t3_thread_launch" : "t3_thread_send",
                args
            )
            receipt.thread = try result.required("threadId")
            receipt.run = try result.required("runId")
            guard thread == nil || thread == receipt.thread else { throw T3Error.invalidResponse }
            try save(receipt)
            return receipt
        }

        public func wait<Value>(
            _ receipt: Receipt, validate: (JSONValue) throws -> Value
        ) async throws -> Value {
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
                try Task.checkCancellation()
                let terminal = ["completed", "failed", "cancelled", "interrupted", "rolled_back"]
                let ended = terminal.contains(result["status"]?.string ?? "")
                if result["timedOut"] == .bool(true), !ended, result["output"] == nil {
                    continue
                }
                guard try saved()?.request == receipt.request else { throw T3Error.mismatch }
                do {
                    guard case let .object(fields)? = result["output"] else {
                        throw T3Error.invalidResponse
                    }
                    let value = try validate(.object(fields))
                    if purpose == "inspect" {
                        var finished = receipt
                        finished.inspected = true
                        try save(finished)
                    }
                    return value
                } catch {
                    if purpose == "server" {
                        try retry(in: thread)
                    } else {
                        UserDefaults.standard.removeObject(forKey: key)
                    }
                    throw error
                }
            }
            throw CancellationError()
        }

        public func waitForPublisher(_ receipt: Receipt) async throws {
            try await wait(receipt) { output in
                guard output["environmentId"] == .string(host),
                      output["purpose"] == .string("publisher"),
                      output["enrolled"] == .bool(true) else { throw T3Error.mismatch }
            }
        }

        public static func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

#endif
