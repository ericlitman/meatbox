import AppKit
import MeatboxCore
import Observation

@MainActor @Observable
final class MacT3Integration {
    enum State: String {
        case disconnected = "Disconnected"
        case connected = "Connected"
        case reconnect = "Reconnect"
        case denied = "Full access required"
        case pending = "Cleanup pending"
        case unavailable = "Unavailable"
    }

    private(set) var state = State.disconnected
    private(set) var pending: [String] = []
    private var task: Task<Void, Never>?
    private var refreshWaiting = false
    var operating: Bool {
        task != nil
    }

    private(set) var server: ServerT3?
    private let store: any T3GrantStore

    private func share(_ grant: T3Grant, server: T3Server, account: AccountId) async {
        try? await store.delivery(grant, server: server, account: account)
    }

    func checkServer(owner: HTTPInboxTransport?) async {
        let status = try? await owner?.serverT3()
        if !Task.isCancelled {
            server = status
        }
    }

    init(store: any T3GrantStore = T3Keychain()) {
        self.store = store
    }

    private func installationFile(_ account: AccountId, _ root: URL) -> URL {
        let slug = AccountDirectory(root: root, accountId: account).directory.lastPathComponent
        return root.appending(path: "t3-installations").appending(component: slug + ".json")
    }

    var publisherObservers: [String: Task<Void, Never>] = [:]
    var publisherStatus: [String: PublisherStatus] = [:]
    var hostUpdates: [String: Task<Void, Never>] = [:]
    var hostUpdateScope = UUID()
    var failedHostUpdates: [String: HostUpdateFailure] = [:]
    var localUpdateBlocked = false
    var outcomes: [String: InstallationOutcome] = [:]
    var projectRule = T3Selection.all(excluding: [])
    var hostNames: [String: String] = [:]
    private(set) var discovered: [URL] = []

    func health(serverHost: String, serverCommand: String?) -> T3Health {
        T3Health(names: hostNames, outcomes: outcomes, publishers: publisherStatus,
                 cleanup: state == .pending ? pending : [], rule: projectRule,
                 serverHost: serverHost, serverStatus: server, serverCommand: serverCommand,
                 updates: failedHostUpdates, localUpdateBlocked: localUpdateBlocked)
    }

    func destination(
        for intent: T3SetupIntent, account: AccountId?, root: URL
    ) throws -> T3SetupIntent.Destination {
        guard intent == .connect, let account else {
            return intent.destination(registered: false)
        }
        let file = installationFile(account, root)
        return try intent.destination(registered: T3Integration.registered(in: file))
    }

    func discover() async {
        discovered = await endpoints()
    }

    private func endpoints() async -> [URL] {
        guard
            let server = try? await T3Discovery.discover(),
            let grant = try? store.read(server),
            let client = try? T3MCPClient(server: server, grant: grant) else { return [] }
        do {
            try await client.start()
            let urls = try await T3Integration.endpoints(client)
            await client.stop()
            return urls
        } catch {
            await client.stop()
            return []
        }
    }

    enum Action { case refresh, uninstall }

    func cancel() {
        stopPublisherObservers()
        stopHostUpdates()
        task?.cancel()
        refreshWaiting = false
        server = nil
    }

    func perform(_ action: Action, owner: HTTPInboxTransport?, root: URL) async {
        if action == .uninstall {
            stopPublisherObservers()
            stopHostUpdates()
            task?.cancel()
        } else if refreshWaiting {
            return
        }
        refreshWaiting = action == .refresh
        let prior = task
        let task = Task {
            await withTaskCancellationHandler {
                await prior?.value
            } onCancel: {
                prior?.cancel()
            }
            if action == .refresh {
                guard !Task.isCancelled else { return }
                refreshWaiting = false
            }
            await execute(action, owner: owner, root: root)
            if action == .refresh, !Task.isCancelled {
                await checkServer(owner: owner)
            }
        }
        self.task = task
        await task.value
        if self.task == task {
            self.task = nil
        }
    }

    private func execute(_ action: Action, owner: HTTPInboxTransport?, root: URL) async {
        let local = await Task {
            if action == .uninstall {
                try await LocalInstallation.skill(
                    "uninstall", binary: MacServiceHelperController.binary
                )
            }
        }.result
        guard let owner, let account = owner.accountId else {
            if action == .uninstall {
                state = pending.isEmpty ? .unavailable : .pending
            }
            return
        }
        let file = installationFile(account, root)
        do {
            if action == .uninstall {
                pending = try await T3Integration.revoke(owner: owner, file: file).sorted()
            }
            try await run(action, owner: owner, file: file)
            try local.get()
        } catch where action == .uninstall && !pending.isEmpty {
            state = .pending
        } catch where Task.isCancelled {
        } catch T3Error.reconnect {
            state = .reconnect
        } catch T3Error.denied {
            state = .denied
        } catch {
            state = pending.isEmpty ? .unavailable : .pending
        }
    }

    private func run(_ action: Action, owner: HTTPInboxTransport, file: URL) async throws {
        let server = try await T3Discovery.discover()
        if action == .uninstall, let account = owner.accountId {
            try await store.delivery(nil, server: server, account: account)
        }
        guard let grant = try store.read(server) else {
            state = pending.isEmpty ? .disconnected : .pending
            return
        }
        let client = try T3MCPClient(server: server, grant: grant)
        let integration = try T3Integration(owner: owner, client: client, file: file)
        if action == .refresh, !integration.registered {
            state = .disconnected
            pending = []
            return
        }
        let remove = action == .uninstall || integration.needsCleanup
        do {
            try await client.start()
            if remove {
                hostNames = integration.names
                try await integration.uninstall()
            } else {
                try await integration.sync()
                try await rollout(integration, client: client, owner: owner)
                if let account = owner.accountId {
                    await share(grant, server: server, account: account)
                }
            }
            pending = integration.pending.sorted()
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
        if remove {
            if pending.isEmpty, try !T3Integration.installed(in: file.deletingLastPathComponent()) {
                try await grant.revoke()
                try store.write(nil, for: server)
            }
            state = pending.isEmpty ? .disconnected : .pending
        } else {
            state = integration.pending.isEmpty || integration.outcomes.values.contains(.configured)
                ? .connected : .unavailable
        }
    }
}

extension MacT3Integration {
    func openLinkedEnvironments() async {
        do {
            let server = try await T3Discovery.discover()
            guard T3Server.loopback(server.endpoint),
                  try NSWorkspace.shared.open(server.linkedEnvironments)
            else { throw T3Error.unreachable }
        } catch {
            state = .unavailable
        }
    }

    func authorize(copyCode: Bool) async throws {
        let server = try await T3Discovery.discover()
        try Task.checkCancellation()
        let grant = try await T3Browser.authorize(server, copyCode: copyCode)
        try Task.checkCancellation()
        try store.write(grant, for: server)
    }

    func connected<Result>(
        _ work: @MainActor (T3MCPClient) async throws -> Result
    ) async throws -> Result {
        let server = try await T3Discovery.discover()
        guard T3Server.loopback(server.endpoint) else { throw T3Error.denied }
        guard let grant = try store.read(server) else { throw T3Error.reconnect }
        let client = try T3MCPClient(server: server, grant: grant)
        do {
            try await client.start()
            let value = try await work(client)
            await client.stop()
            try Task.checkCancellation()
            return value
        } catch {
            await client.stop()
            throw error
        }
    }

    func linkedHosts() async throws -> [LinkedHost] {
        try await connected { client in
            var hosts: [LinkedHost] = []
            for (id, host) in try await T3Integration.environments(client) {
                guard id != client.server.environmentId,
                      host["access"] == .string("full-access") else { continue }
                try Task.checkCancellation()
                let info = try? await client.call("t3_environment_read",
                                                  ["environmentId": .string(id)])
                let system: LinkedHost.System?
                switch info?["platform"]?["os"]?.string {
                case "darwin": system = .mac
                case "linux": system = .linux
                case "windows": continue
                default: system = nil
                }
                hosts.append(LinkedHost(id: id, name: host["label"]?.string ?? id, system: system))
            }
            return hosts.sorted { $0.name < $1.name }
        }
    }

    func pairingHost(
        _ environment: String, available: Set<String>, owner: HTTPInboxTransport?, root: URL
    ) -> PairingHost {
        guard let account = owner?.accountId else { return PairingHost() }
        return T3Integration.pairingHost(
            environment, available: available, file: installationFile(account, root)
        )
    }

    func projects(
        owner: HTTPInboxTransport, root: URL, keeping edits: ProjectSelection?
    ) async throws -> ProjectSelection {
        guard let id = owner.accountId else { throw PairingProblem.changed }
        return try await connected { client in
            let integration = try T3Integration(owner: owner, client: client,
                                                file: installationFile(id, root))
            return try await integration.inventory(keeping: edits)
        }
    }

    func install(
        _ selections: ProjectSelection?, owner: HTTPInboxTransport, root: URL
    ) async throws -> [InstallationOutcome: [String]] {
        guard let id = owner.accountId else { throw PairingProblem.changed }
        await task?.value
        try Task.checkCancellation()
        return try await connected { client in
            let integration = try T3Integration(owner: owner, client: client,
                                                file: installationFile(id, root))
            guard !integration.needsCleanup else { throw T3Error.foreignEntry }
            if let selections {
                try await integration.sync(selections)
            } else {
                try await integration.sync()
            }
            try await rollout(integration, client: client, owner: owner)
            try Task.checkCancellation()
            pending = integration.pending.sorted()
            if pending.isEmpty || integration.outcomes.values.contains(.configured) {
                state = .connected
                if let grant = try? store.read(client.server) {
                    await share(grant, server: client.server, account: id)
                }
                try? await LocalInstallation.skill(
                    "install", binary: MacServiceHelperController.binary
                )
            } else {
                state = .unavailable
            }
            await checkServer(owner: owner)
            var results: [InstallationOutcome: [String]] = [:]
            for (host, outcome) in integration.outcomes {
                let label = integration.names[host] ?? ""
                results[outcome, default: []].append(label.isEmpty ? host : label)
            }
            return results.mapValues { $0.sorted() }
        }
    }
}

extension MacWorkspace {
    func monitorApprovals() {
        guard NSApp.isActive, coordinator?.locked == false else { return }
        approval.start(
            transport,
            resolveAccount: { [enrollment] in try await enrollment.export($0).account },
            present: { [weak self] in
                self?.coordinator?.settings()
            },
            resolveHost: { [weak self] environment, available in
                guard let self else { return PairingHost() }
                return t3Integration.pairingHost(
                    environment, available: available, owner: transport, root: root
                )
            },
            approved: { [weak self] in
                Task { await self?.updateT3(.refresh) }
            }
        )
    }

    func updateT3(_ action: MacT3Integration.Action) async {
        guard !preview, !switching, setup.step != .installing else { return }
        await t3Integration.perform(action, owner: transport, root: root)
        guard action == .refresh else { return }
        if hostUpdateLoop == nil {
            hostUpdateLoop = Task { [weak self] in
                while await (try? Task.sleep(for: .seconds(3600))) != nil {
                    await self?.updateLinkedHosts()
                }
            }
        }
        await updateLinkedHosts()
    }

    private func updateLinkedHosts() async {
        guard !switching, !setup.busy, let current else { return }
        await t3Integration.updateLinkedHosts(for: current)
    }
}
