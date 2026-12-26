#if os(macOS)
    import CryptoKit
    import Foundation
    @testable import MeatboxCore
    import os
    import Testing

    @MainActor struct LinkedHostSetupTests {
        let peer = OSAllocatedUnfairLock(initialState: LinkedHostPeer())
        let host = UUID().uuidString
        private let root = testDirectory()
        let server: RoutingServer
        let url: URL

        init() async throws {
            server = try RoutingServer { [peer] line, data in
                peer.withLock { try? $0.response(line, data) }
            }
            url = try await server.start()
        }

        func client(_ endpoint: URL) throws -> T3MCPClient {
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
        private func startPublisher(
            _ setup: LinkedHostSetup, owner: HTTPInboxTransport
        ) async throws -> PublisherStatus {
            let scope = PublisherScope(allowAllProjects: false, projectIds: ["project"])
            return try await setup.startPublisher(scope: scope, command: { grant in
                LinkedHostSetup.publisherCommand(url: "https://example.invalid", accountId: "demo",
                                                 key: "key", environment: host, grant: grant,
                                                 release: .synthetic("0.3.0"))
            }, runner: runner, owner: owner)
        }

        @Test func publisherLaunchRequiresServerState() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let owner = try owner(url)
            let setup = try LinkedHostSetup(host: host, purpose: "publisher", client: client(url))
            defer { UserDefaults.standard.removeObject(forKey: setup.key) }
            peer.withLock { $0.states = [.pending, .enrolled, .absent, .absent, .enrolled] }
            func start() async throws -> PublisherStatus {
                try await startPublisher(setup, owner: owner)
            }
            #expect(try await start() == .running)
            #expect(try await start() == .enrolled)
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
            #expect(!message.contains("approval"))
            #expect(!message.contains("comparison code"))
            #expect(message.contains(CLIRelease.synthetic("0.3.0").installCommand()))
            #expect(message.contains("--grant='grant.synthetic'"))
            let grant = JSONValue.object([
                "environmentId": .string(host), "allowAllProjects": .bool(false),
                "approvedProjectIds": .array([.string("project")]),
            ])
            #expect(peer.withLock { $0.grants } == [grant])
            #expect(peer.withLock { $0.decisions } == 0)
            #expect(try await start() == .enrolled)
            #expect(peer.withLock { $0.organized.count } == 1)
            #expect(UserDefaults.standard.data(forKey: setup.key) == nil)
        }

        @Test func publisherRecoversWithoutAnotherGrant() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let owner = try owner(url)
            let first = try LinkedHostSetup(host: host, purpose: "publisher", client: client(url))
            defer { UserDefaults.standard.removeObject(forKey: first.key) }
            let receipt = try first.load()
            peer.withLock { $0.states = [.absent, .absent] }
            _ = try await startPublisher(first, owner: owner)
            try UserDefaults.standard.set(JSONEncoder().encode(receipt), forKey: first.key)
            let next = try LinkedHostSetup(host: host, purpose: "publisher", client: client(url))
            #expect(try await startPublisher(next, owner: owner) == .running)
            #expect(try next.load().thread == host)
            #expect(peer.withLock { $0.grants.count } == 1)
            #expect(peer.withLock { $0.launches.count } == 1)
        }

        @Test(arguments: [true, false])
        func publisherWaitsForLaterRunAndEnrollment(archiveFails: Bool) async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let owner = try owner(url)
            let setup = try LinkedHostSetup(host: host, purpose: "publisher", client: client(url))
            defer { UserDefaults.standard.removeObject(forKey: setup.key) }
            peer.withLock {
                $0.states = [.absent, .enrolled, .pending, .enrolled, .enrolled]
                $0.settled = [false, true]
                $0.archiveFails = archiveFails
            }
            _ = try await startPublisher(setup, owner: owner)
            try await setup.waitForPublisher(owner: owner)
            #expect(UserDefaults.standard.data(forKey: setup.key) == nil)
            #expect(peer.withLock { $0.waits } == [false, true, true, true, false])
            #expect(peer.withLock { $0.settled.isEmpty })
            let archive = JSONValue.object([
                "environmentId": .string(host), "threadId": .string(host),
                "action": .string("archive"),
            ])
            #expect(peer.withLock { $0.organized } == [archive])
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
            _ = try await startPublisher(setup, owner: owner)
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
            _ = try await startPublisher(setup, owner: owner)
            let enrolled = try setup.load().request
            #expect(enrolled != failed)
            try await setup.waitForPublisher(owner: owner)
            #expect(UserDefaults.standard.data(forKey: setup.key) == nil)
            peer.withLock { $0.states = [.absent] }
            _ = try await startPublisher(setup, owner: owner)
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
            func start(_ setup: LinkedHostSetup) async throws -> PublisherStatus {
                try await startPublisher(setup, owner: owner)
            }
            #expect(try await start(old) == .running)
            try await old.waitForPublisher(owner: owner)
            #expect(try await start(moved) == .enrolled)
            #expect(peer.withLock { $0.launches.count } == 1)
            #expect(try await start(moved) == .running)
            #expect(try await start(moved) == .running)
            #expect(peer.withLock { $0.launches.count } == 2)
        }

        @Test func registrationConflictsSkipPublisherSetup() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let client = try client(url)
            let owner = try owner(url)
            let integration = try T3Integration(owner: owner, client: client,
                                                file: root.appending(path: "record.json"))
            let foreign = JSONValue.object(["enabled": .bool(true)])
            peer.withLock { $0.entries = ["local": foreign] }
            try await integration.sync(["empty": .selected([])])
            #expect(integration.outcomes == ["probe": .configured, "local": .conflict,
                                             "linked": .configured])
            #expect(integration.pending == ["local"])
            #expect(peer.withLock { $0.entries["probe"]?["enabled"] } == .bool(true))
            guard case .unavailable(.restricted) = integration.publishers["probe"] else {
                Issue.record("Expected an independent provider probe failure")
                return
            }
            #expect(integration.publishers["empty"] == nil)
            #expect(integration.publishers["local"] == nil)
            #expect(peer.withLock { $0.entries["local"] } == foreign)
            guard case let .ready(runner, scope) = integration.publishers["linked"] else {
                Issue.record("Expected a publisher on the registered linked host")
                return
            }
            #expect(runner.instance == "pi")
            #expect(scope.allowAllProjects)
        }

        @Test func adoptsStaleProjectOverridesWithoutPriorRecord() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appending(path: "record.json")
            let integration = try T3Integration(owner: owner(url), client: client(url), file: file)
            let archived = "archived-project"
            let included = "included-project"
            let override = JSONValue.object(["enabled": .bool(false)])
            peer.withLock {
                $0.links = []
                $0.projects["local"] = [(archived, true), (included, false)].map {
                    .object(["title": .string($0), "workspaceRoot": .string(root.path),
                             "id": .string($0), "archivedAt": $1 ? .string("2026-01-01") : .null])
                }
                $0.entries["local/" + archived] = override
                $0.entries["local/" + included] = override
            }
            try await integration.sync(["local": .all(excluding: [])])
            #expect(integration.outcomes == ["local": .configured])
            #expect(integration.pending.isEmpty)
            #expect(peer.withLock { $0.entries["local/" + archived] } == override)
            #expect(peer.withLock { $0.entries["local/" + included] } == nil)
            let expected = JSONValue.object([
                "url": .string("https://example.invalid/mcp"),
                "enabled": .bool(true),
                "headers": .object(["Authorization": .string("Bearer synthetic")]),
            ])
            #expect(peer.withLock { $0.entries["local"] } == expected)
            let record = try T3Record.load(file)
            let fingerprint = try SHA256.hash(data: Data(override.canonicalJSON().utf8)).hex
            #expect(record.hosts["local"]?.entries[archived] == fingerprint)
            #expect(record.hosts["local"]?.entries[included] == nil)
            guard case let .ready(runner, _) = integration.publishers["local"] else {
                Issue.record("Expected ready publisher on configured host")
                return
            }
            #expect(runner.instance == "muse")
        }

        @Test func replacesStaleEnvironmentEntryMatchingTargetURL() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let integration = try T3Integration(
                owner: owner(url), client: client(url), file: root.appending(path: "record.json")
            )
            let stale = JSONValue.object([
                "url": .string("https://example.invalid/mcp"),
                "enabled": .bool(false),
                "headers": .object(["Authorization": .string("Bearer revoked")]),
            ])
            peer.withLock {
                $0.links = []
                $0.entries["local"] = stale
            }
            try await integration.sync()
            #expect(integration.outcomes == ["local": .configured])
            #expect(integration.pending.isEmpty)
            let expected = JSONValue.object([
                "url": .string("https://example.invalid/mcp"),
                "enabled": .bool(true),
                "headers": .object(["Authorization": .string("Bearer synthetic")]),
            ])
            #expect(peer.withLock { $0.entries["local"] } == expected)
            #expect(peer.withLock { $0.installations } == ["local"])
        }

        @Test(arguments: [
            JSONValue.object([
                "url": .string("https://other.invalid/mcp"),
                "enabled": .bool(true),
                "headers": .object(["Authorization": .string("Bearer other")]),
            ]),
            JSONValue.object([
                "command": .string("meatbox"),
                "url": .string("https://example.invalid/mcp"),
            ]),
        ])
        func foreignEnvironmentEntryReportsConflictWithoutInstallation(
            foreign: JSONValue
        ) async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            let integration = try T3Integration(
                owner: owner(url), client: client(url), file: root.appending(path: "record.json")
            )
            peer.withLock {
                $0.links = []
                $0.entries["local"] = foreign
            }
            try await integration.sync()
            #expect(integration.outcomes == ["local": .conflict])
            #expect(integration.pending == ["local"])
            #expect(peer.withLock { $0.entries["local"] } == foreign)
            #expect(peer.withLock { $0.installations.isEmpty })
            #expect(integration.publishers["local"] == nil)
        }
    }
#endif
