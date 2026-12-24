#if os(macOS)
    import Foundation

    public struct PublisherScope: Sendable, Equatable {
        let allowAllProjects: Bool
        let projectIds: Set<String>
    }

    public extension T3Integration {
        enum Publisher {
            case ready(HostProviders.Runner, PublisherScope)
            case unavailable(InstallationOutcome)
        }
    }

    public enum PublisherStatus: Sendable, Equatable {
        case enrolled, running, incomplete
        case unavailable(InstallationOutcome)
    }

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
            _ command: String, output: JSONValue?, runner: HostProviders.Runner? = nil,
            thread: String? = nil
        ) async throws -> Receipt {
            let receipt = try await prepare(thread: thread)
            return try await launch(receipt, command: command, output: output, runner: runner,
                                    thread: thread)
        }

        private func prepare(thread: String?) async throws -> Receipt {
            var receipt = try load()
            if receipt.run == nil, client.generation != receipt.generation {
                receipt = try await recover(receipt, thread: thread)
                try save(receipt)
            }
            if receipt.thread != nil, receipt.run != nil {
                guard thread == nil || receipt.thread == thread else { throw T3Error.mismatch }
            }
            return receipt
        }

        private func launch(
            _ receipt: Receipt, command: String, output: JSONValue?,
            runner: HostProviders.Runner?, thread: String?
        ) async throws -> Receipt {
            if receipt.run != nil {
                return receipt
            }
            var receipt = receipt
            let instruction = output == nil
                ? "Do not search for tools. When the command exits, reply with its final output."
                : """
                It may wait several minutes for approval on the Mac.
                Show any public comparison code in this thread as soon as the command prints it.
                Never approve a pairing request or claim a server yourself.
                Return the final public JSON object through t3_submit_output.
                """
            var args: [String: JSONValue] = [
                "environmentId": .string(host), "clientRequestId": .string(receipt.request),
                "message": .string("""
                \(receipt.title)
                Run only the command below, directly in this host's normal shell, in the \
                foreground, and wait for it to exit.
                Do not look for a sandbox or a restricted user. Never read credentials, \
                settings, or the environment.
                \(instruction)
                \(command)
                """),
            ]
            args["outputSchema"] = output
            if let thread {
                args["threadId"] = .string(thread)
            } else {
                guard let runner else { throw T3Error.absent }
                args["modelSelection"] = .object([
                    "instanceId": .string(runner.instance), "model": .string(runner.model),
                ])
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

        private static let terminal = [
            "completed",
            "failed",
            "cancelled",
            "interrupted",
            "rolled_back",
        ]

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
                let ended = Self.terminal.contains(result["status"]?.string ?? "")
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
    }

    public extension LinkedHostSetup {
        func startPublisher(
            scope: PublisherScope, command: (String) -> String,
            runner: HostProviders.Runner, owner: HTTPInboxTransport
        ) async throws -> PublisherStatus {
            let state = try await owner.publisherState(on: host, waiting: false)
            if state == .pending {
                return .running
            }
            if state == .enrolled, try saved() == nil {
                return .enrolled
            }
            let receipt = try await prepare(thread: nil)
            if state == .enrolled {
                try await archive(receipt)
                return .enrolled
            }
            if receipt.run == nil {
                let grant = try await owner.publisherGrant(environment: host, scope: scope)
                _ = try await launch(receipt, command: command(grant), output: nil,
                                     runner: runner, thread: nil)
            }
            return .running
        }

        private func archive(_ receipt: Receipt) async throws {
            if let thread = receipt.thread {
                _ = try? await client.call("t3_thread_organize", [
                    "environmentId": .string(host), "threadId": .string(thread),
                    "action": .string("archive"),
                ])
            }
            try forget(receipt)
        }

        func waitForPublisher(owner: HTTPInboxTransport) async throws {
            while !Task.isCancelled {
                let state = try await owner.publisherState(on: host, waiting: true)
                if state == .pending {
                    continue
                }
                let receipt = try saved()
                guard let receipt, let thread = receipt.thread else {
                    guard state == .enrolled else { throw T3Error.mismatch }
                    try forget(receipt)
                    return
                }
                guard try await settled(thread) else { continue }
                switch try await owner.publisherState(on: host, waiting: false) {
                case .enrolled:
                    try await archive(receipt)
                    return
                case .pending: continue
                case .absent:
                    try Task.checkCancellation()
                    try forget(receipt)
                    throw T3Error.mismatch
                }
            }
            throw CancellationError()
        }

        private func forget(_ receipt: Receipt?) throws {
            if let receipt, try saved()?.request == receipt.request {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        private func settled(_ thread: String) async throws -> Bool {
            let result = try await client.call("t3_thread_wait", [
                "environmentId": .string(host), "threadId": .string(thread),
                "timeoutMs": .number(30000), "untilDelegatedWorkSettled": .bool(true),
            ])
            guard result["threadId"] == .string(thread) else { throw T3Error.mismatch }
            return result["timedOut"] != .bool(true)
                && Self.terminal.contains(result["status"]?.string ?? "")
        }

        static let pinnedInstall = """
        file=$(mktemp) && \\
        curl -fsSL -o "$file" https://raw.githubusercontent.com/ericlitman/meatbox/\
        37f4846268ae3c568947304fbd31f4c88902ce81/scripts/install.sh && \\
        if command -v sha256sum >/dev/null; then sum=$(sha256sum "$file"); \
        else sum=$(shasum -a 256 "$file"); fi && \\
        test "${sum%% *}" = \
        6c1658c0445dbdb594f02e202f0fc5d1486340d7862cf34d107f043c5f079ae1 && \\
        sh "$file" --version v0.1.2 --install-dir "$HOME/.local/share/meatbox/bin"
        """

        static let binary = #""$HOME/.local/share/meatbox/bin/meatbox""#

        static func publisherCommand(
            url: String, accountId: String, key: String, environment: String,
            grant: String? = nil
        ) -> String {
            let command = """
            \(binary) setup publisher --url \(quote(url)) --account-id \(quote(accountId)) \
            --key=\(quote(key)) --environment-id \(quote(environment))
            """
            let ready = grant == nil
                ? "\(binary) setup publisher --help >/dev/null 2>&1"
                : "\(binary) setup publisher --help 2>&1 | grep -q -- '--grant'"
            let install = """
            if ! test -x \(binary) || ! \(ready); then
            \(pinnedInstall)
            fi
            """
            guard let grant else {
                return "\(install) && \(command)"
            }
            return """
            \(install) && if ! \(ready); then
            echo 'Install a Meatbox CLI with publisher grant support and retry.' >&2
            exit 1
            fi && \(command) --grant=\(quote(grant))
            """
        }

        static func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

#endif
