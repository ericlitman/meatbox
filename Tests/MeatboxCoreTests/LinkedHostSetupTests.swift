#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import os
    import Testing

    private struct Peer {
        var launches: [JSONValue] = []
        var entries: [String: JSONValue] = [:]
        var failed = false
        var states: [PublisherState?] = []
        var settled: [Bool] = []
        var waits: [Bool] = []

        static func provider(_ kind: String) -> JSONValue {
            .object(["driverKind": .string(kind), "providerInstanceId": .string(kind),
                     "models": .array([.object(["id": .string("model")])]),
                     "canRunChildTask": .bool(true), "constraints": .array([])])
        }

        mutating func call(_ name: String, _ args: JSONValue) throws -> JSONValue {
            let host = args["environmentId"]?.string ?? "local"
            switch name {
            case "t3_environment_read":
                return .object(["environmentId": .string(host)])
            case "t3_environment_links":
                return .object(["links": .array(["linked", "empty", "probe"].map {
                    .object(["environmentId": .string($0), "status": .string("reachable"),
                             "access": .string("full-access")])
                })])
            case "orchestrator_capabilities":
                if host == "probe" {
                    throw T3Error.denied
                }
                let provider = Self.provider(host == "local" ? "muse" : "pi")
                return .object(["runtimeMode": .string("full-access"),
                                "providers": .array([provider])])
            case "t3_project_list":
                return .object(["projects": .array([]), "nextCursor": .null])
            case "t3_mcp_servers_read":
                let servers = entries[host].map { ["meatbox": $0] } ?? [:]
                return .object(["servers": .object(servers)])
            case "t3_mcp_server_update":
                entries[host] = args["server"]
                return .object([:])
            default:
                return try thread(name, args, host)
            }
        }

        mutating func thread(
            _ name: String, _ args: JSONValue, _ host: String
        ) throws -> JSONValue {
            switch name {
            case "t3_thread_list":
                let matches = launches.filter { $0["clientRequestId"] == args["titleContains"] }
                return .object(["threads": .array(matches.map {
                    .object(["title": $0["title"] ?? .null, "threadId": .string(host),
                             "latestRunId": $0["clientRequestId"] ?? .null])
                })])
            case "t3_thread_read":
                return .object(["hasMore": .bool(false), "items": .array(launches.map {
                    .object([
                        "text": $0["message"] ?? .null,
                        "runId": $0["clientRequestId"] ?? .null,
                    ])
                })])
            case "t3_thread_launch", "t3_thread_send":
                launches.append(args)
                return try .object(["threadId": .string(host),
                                    "runId": .string(args.required("clientRequestId"))])
            case "t3_thread_wait":
                var result = ["threadId": JSONValue.string(host),
                              "runId": args["runId"] ?? .null, "timedOut": .bool(false)]
                if args["runId"] == nil {
                    #expect(args["untilOutput"] == nil)
                    #expect(args["untilDelegatedWorkSettled"] == .bool(true))
                    #expect(args["timeoutMs"] == .number(30000))
                    guard !settled.isEmpty else { throw T3Error.denied }
                    let done = settled.removeFirst()
                    result["timedOut"] = .bool(!done)
                    result["status"] = .string(done ? "completed" : "running")
                    result["runId"] = .string("later-run")
                } else if failed {
                    result["status"] = .string("failed")
                } else {
                    result["output"] = .object([:])
                }
                return .object(result)
            default:
                Issue.record("Unexpected tool \(name)")
                throw T3Error.invalidResponse
            }
        }

        mutating func response(_ line: String, _ body: Data) throws -> String {
            let value: String
            if line.hasPrefix("GET /v1/session ") {
                value = """
                {"accountId":"synthetic","accountDisplayName":"Example","credentialId":"device",
                "publicKeyEd25519":"\(serverSigningKey.publicKey.rawRepresentation.base64URL)",
                "publicUrl":"https://example.invalid","credentialKind":"owner_device","label":"Mac",
                "allowAllProjects":true,"allowedProjectIds":[],"allowedOperations":["*"],
                "configVersion":1,"serverTime":"2026-01-01T00:00:00Z"}
                """
            } else if line.hasPrefix("GET /v1/pair/requests?publisherEnvironmentId=") {
                waits.append(line.contains("&waitSeconds=30 "))
                guard !states.isEmpty else { throw T3Error.invalidResponse }
                if let state = states.removeFirst() {
                    value = #"{"requests":[],"publisher":"\#(state.rawValue)"}"#
                } else {
                    value = #"{"requests":[]}"#
                }
            } else if line.hasPrefix("GET /v1/projects ") {
                value = #"{"bindings":[]}"#
            } else if line.hasPrefix("POST /v1/t3/installations ") {
                value = #"{"installationId":"id","credentialId":"credential","token":"synthetic"}"#
            } else {
                let rpc = try JSONDecoder().decode(JSONValue.self, from: body)
                guard let params = rpc["params"], let args = params["arguments"],
                      let identifier = rpc["id"] else { throw T3Error.invalidResponse }
                let result: JSONValue
                do {
                    let content = try call(params.required("name"), args)
                    result = .object(["structuredContent": content])
                } catch {
                    result = .object(["isError": .bool(true), "structuredContent": .object([:])])
                }
                value = try JSONValue.object(["id": identifier, "result": result]).canonicalJSON()
            }
            return "HTTP/1.1 200 OK\r\nX-Meatbox-Account-Id: synthetic\r\nConnection: close\r\n"
                + "Content-Length: \(value.utf8.count)\r\n\r\n" + value
        }
    }

    @MainActor struct LinkedHostSetupTests {
        private let peer = OSAllocatedUnfairLock(initialState: Peer())
        private let host = UUID().uuidString
        private let root = testDirectory()

        private let server: RoutingServer
        private let url: URL

        init() async throws {
            server = try RoutingServer { [peer] line, data in
                peer.withLock { try? $0.response(line, data) }
            }
            url = try await server.start()
        }

        private func client(_ endpoint: URL) throws -> T3MCPClient {
            let server = T3Server(environmentId: "local", endpoint: endpoint.appending(path: "mcp"),
                                  home: root)
            let grant = T3Grant(
                environmentId: "local",
                issuer: server.issuer,
                clientId: "synthetic",
                token: "synthetic",
                expiresAt: .distantFuture,
                revocation: endpoint
            )
            return try T3MCPClient(server: server, grant: grant)
        }

        private let runner = HostProviders.Runner(instance: "pi", model: "model")

        private func owner(_ url: URL) throws -> HTTPInboxTransport {
            let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
            let store = InMemoryCredentialStore()
            store.setToken("mbx_owner_device_device.synthetic", for: account.accountId)
            return try HTTPInboxTransport(endpoint: url, account: account,
                                          publicKeyEd25519: serverSigningKey.publicKey
                                              .rawRepresentation.base64URL, credentials: store)
        }

        private func launch(_ setup: LinkedHostSetup) async throws -> LinkedHostSetup.Receipt {
            try await setup.launch(setup.purpose, output: .object([:]), runner: runner)
        }

        @Test(arguments: [true, false])
        func reconnectRecoversOrReplacesUnrecordedLaunch(accepted: Bool) async throws {
            defer { withExtendedLifetime(server) {} }
            defer { LinkedHostSetup.finishInstallation(on: host) }
            let initial = try LinkedHostSetup(host: host, purpose: "inspect", client: client(url))
            let original = try initial.load()
            if accepted {
                peer.withLock { $0.launches = [.object([
                    "title": .string(original.title),
                    "clientRequestId": .string(original.request),
                ])] }
            }
            let next = try LinkedHostSetup(host: host, purpose: "inspect", client: client(url))
            let receipt = try await launch(next)
            #expect((receipt.request == original.request) == accepted)
            #expect(receipt.generation == next.client.generation)
            #expect(receipt.run == receipt.request)
            #expect(peer.withLock { $0.launches.count } == 1)
        }

        @Test func reconnectAdoptsServerRunOnTheInspectThread() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { LinkedHostSetup.finishInstallation(on: host) }
            let initial = try LinkedHostSetup(host: host, purpose: "server", client: client(url))
            let original = try initial.load()
            peer.withLock {
                $0.launches.append(.object(["message": .string(original.title + "\nserver"),
                                            "clientRequestId": .string(original.request)]))
            }
            let next = try LinkedHostSetup(host: host, purpose: "server", client: client(url))
            let receipt = try await next.launch("server", output: .object([:]), thread: host)
            #expect(receipt.run == original.request)
            #expect(peer.withLock { $0.launches.count } == 1)
        }

        @Test func failedRunRetriesAndCompletedInstallStartsFresh() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { LinkedHostSetup.finishInstallation(on: host) }
            let client = try client(url)
            let inspect = LinkedHostSetup(host: host, purpose: "inspect", client: client)
            let initial = try await launch(inspect)
            try await inspect.wait(initial) { _ in }
            let setup = LinkedHostSetup(host: host, purpose: "server", client: client)
            let failed = try await setup.launch("server", output: .object([:]), thread: host)
            peer.withLock { $0.failed = true }
            await #expect(throws: T3Error.invalidResponse) { try await setup.wait(failed) { _ in } }
            peer.withLock { $0.failed = false }
            try LinkedHostSetup.beginInstallation(on: host)
            #expect(try inspect.load().request == initial.request)
            let retry = try await setup.launch("server", output: .object([:]), thread: host)
            #expect(retry.request != failed.request)
            try await setup.wait(retry) { _ in }
            LinkedHostSetup.finishInstallation(on: host)
            #expect(UserDefaults.standard.data(forKey: setup.key) == nil)
            let fresh = try await launch(inspect)
            #expect(fresh.request != initial.request)
            try await inspect.wait(fresh) { _ in }
            try LinkedHostSetup.beginInstallation(on: host)
            #expect(try await launch(inspect).request != fresh.request)
        }
    }

    extension LinkedHostSetupTests {
        @Test func publisherLaunchRequiresServerState() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let owner = try owner(url)
            let setup = try LinkedHostSetup(host: host, purpose: "publisher", client: client(url))
            defer { UserDefaults.standard.removeObject(forKey: setup.key) }
            peer.withLock { $0.states = [.pending, .enrolled, nil, .absent, .absent] }
            func start() async throws -> PublisherRollout {
                try await setup.startPublisher("cmd", runner: runner, owner: owner)
            }
            #expect(try await start() == .running)
            #expect(try await start() == .enrolled)
            #expect(try await start() == .outdatedServer)
            #expect(peer.withLock { $0.launches.isEmpty })
            #expect(try await start() == .running)
            #expect(try await start() == .running)
            let launches = peer.withLock { $0.launches }
            #expect(launches.count == 1)
            let args = try #require(launches.first)
            #expect(args["outputSchema"] == nil)
            let message = try args.required("message")
            #expect(message.contains("in the foreground, and wait for it to exit"))
            #expect(!message.contains("t3_submit_output"))
        }

        @Test func publisherWaitsForLaterRunAndEnrollment() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let owner = try owner(url)
            let setup = try LinkedHostSetup(host: host, purpose: "publisher", client: client(url))
            defer { UserDefaults.standard.removeObject(forKey: setup.key) }
            peer.withLock {
                $0.states = [.absent, .enrolled, .pending, .enrolled, .enrolled]
                $0.settled = [false, true]
            }
            _ = try await setup.startPublisher("cmd", runner: runner, owner: owner)
            try await setup.waitForPublisher(owner: owner)
            #expect(UserDefaults.standard.data(forKey: setup.key) == nil)
            #expect(peer.withLock { $0.waits } == [false, true, true, true, false])
            #expect(peer.withLock { $0.settled.isEmpty })
        }

        @Test func failedPublisherRetries() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let owner = try owner(url)
            let setup = try LinkedHostSetup(host: host, purpose: "publisher", client: client(url))
            defer { UserDefaults.standard.removeObject(forKey: setup.key) }
            peer.withLock {
                $0.states = [.absent, .absent, .absent]
                $0.settled = [false]
            }
            _ = try await setup.startPublisher("cmd", runner: runner, owner: owner)
            let failed = try setup.load().request
            await #expect(throws: T3Error.denied) { try await setup.waitForPublisher(owner: owner) }
            #expect(try setup.load().request == failed)
            peer.withLock {
                $0.states = [.absent, .absent, .absent, .enrolled, .enrolled]
                $0.settled = [true, true]
            }
            await #expect(throws: T3Error.mismatch) {
                try await setup.waitForPublisher(owner: owner)
            }
            #expect(UserDefaults.standard.data(forKey: setup.key) == nil)
            _ = try await setup.startPublisher("cmd", runner: runner, owner: owner)
            let enrolled = try setup.load().request
            #expect(enrolled != failed)
            try await setup.waitForPublisher(owner: owner)
            #expect(UserDefaults.standard.data(forKey: setup.key) == nil)
            peer.withLock { $0.states = [.absent] }
            _ = try await setup.startPublisher("cmd", runner: runner, owner: owner)
            #expect(try peer.withLock { $0.launches.compactMap { $0["clientRequestId"]?.string } }
                == [failed, enrolled, setup.load().request])
        }

        @Test func movedEndpointLaunchesOnlyForAbsentHosts() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let owner = try owner(url)
            let client = try client(url)
            func setup(_ endpoint: String, _ migrationSeq: UInt64) throws -> LinkedHostSetup {
                let account = try ServerAccount(id: AccountId("synthetic"), name: "",
                                                endpoint: #require(URL(string: endpoint)),
                                                key: "key")
                let purpose = LinkedHostSetup.publisherPurpose(for: account,
                                                               migrationSeq: migrationSeq)
                return LinkedHostSetup(host: host, purpose: purpose, client: client)
            }
            let old = try setup("https://old.example", 0)
            let moved = try setup("https://new.example", 1)
            let returned = try setup("https://old.example", 2)
            #expect(returned.purpose != old.purpose)
            defer {
                for item in [old, moved, returned] {
                    UserDefaults.standard.removeObject(forKey: item.key)
                }
            }
            peer.withLock {
                $0.states = [.absent, .enrolled, .enrolled, .enrolled, .absent, .absent]
                $0.settled = [true]
            }
            func start(_ setup: LinkedHostSetup) async throws -> PublisherRollout {
                try await setup.startPublisher("publisher", runner: runner, owner: owner)
            }
            #expect(try await start(old) == .running)
            try await old.waitForPublisher(owner: owner)
            #expect(try await start(moved) == .enrolled)
            #expect(peer.withLock { $0.launches.count } == 1)
            #expect(try await start(moved) == .running)
            #expect(try await start(moved) == .running)
            #expect(peer.withLock { $0.launches.count } == 2)
        }

        @Test func registrationAndPublisherFailuresAreIndependent() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let client = try client(url)
            let owner = try owner(url)
            let integration = try T3Integration(owner: owner, client: client,
                                                file: root.appending(path: "record.json"))
            let foreign = JSONValue.object(["enabled": .bool(true)])
            peer.withLock { $0.entries = ["local": foreign, "linked": foreign] }
            try await integration.sync(["empty": .selected([])])
            #expect(integration.outcomes == ["probe": .configured, "local": .failed,
                                             "linked": .failed])
            #expect(integration.pending == ["local", "linked"])
            #expect(peer.withLock { $0.entries["probe"]?["enabled"] } == .bool(true))
            guard case .unavailable(.restricted) = integration.publishers["probe"] else {
                Issue.record("Expected an independent provider probe failure")
                return
            }
            for name in ["local", "linked", "empty"] {
                guard case let .ready(runner) = integration.publishers[name] else {
                    Issue.record("Missing publisher for \(name)")
                    continue
                }
                let setup = LinkedHostSetup(
                    host: name,
                    purpose: "publisher.\(host)",
                    client: client
                )
                defer { UserDefaults.standard.removeObject(forKey: setup.key) }
                peer.withLock {
                    $0.states = [.absent, .enrolled, .enrolled]
                    $0.settled = [true]
                }
                _ = try await setup.startPublisher("publisher", runner: runner, owner: owner)
                try await setup.waitForPublisher(owner: owner)
            }
            let providers = peer.withLock {
                $0.launches.compactMap { $0["modelSelection"]?["instanceId"]?.string }
            }
            #expect(providers == ["muse", "pi", "pi"])
            #expect(peer.withLock { $0.entries["local"] } == foreign)
            #expect(peer.withLock { $0.entries["linked"] } == foreign)
        }
    }
#endif
