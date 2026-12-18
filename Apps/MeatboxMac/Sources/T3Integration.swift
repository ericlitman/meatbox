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
    var operating: Bool {
        task != nil
    }

    private let store: any T3GrantStore

    init(store: any T3GrantStore = T3Keychain()) {
        self.store = store
    }

    private(set) var discovered: [URL] = []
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

    enum Action { case connect, refresh, uninstall }

    func cancel() {
        task?.cancel()
    }

    func perform(_ action: Action, owner: HTTPInboxTransport?, root: URL) async {
        let prior = task
        guard prior == nil || action == .uninstall else { return }
        prior?.cancel()
        let task = Task {
            await prior?.value
            await execute(action, owner: owner, root: root)
        }
        self.task = task
        await task.value
        if self.task == task {
            self.task = nil
        }
    }

    private func execute(_ action: Action, owner: HTTPInboxTransport?, root: URL) async {
        let local = Result {
            if action == .uninstall {
                try LocalInstallation.skill("uninstall", binary: MacServiceHelperController.binary)
            }
        }
        guard let owner, let account = owner.accountId else {
            if action == .uninstall {
                state = pending.isEmpty ? .unavailable : .pending
            }
            return
        }
        let slug = AccountDirectory(root: root, accountId: account).directory.lastPathComponent
        let file = root.appending(path: "t3-installations").appending(component: slug + ".json")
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
        let grant: T3Grant
        if action == .connect {
            grant = try await T3Browser.authorize(server)
            try store.write(grant, for: server)
        } else if let saved = try store.read(server) {
            grant = saved
        } else {
            state = pending.isEmpty ? .disconnected : .pending
            return
        }
        let client = try T3MCPClient(server: server, grant: grant)
        let integration = try T3Integration(owner: owner, client: client, file: file)
        let remove = action == .uninstall || integration.needsCleanup
        do {
            try await client.start()
            if remove {
                try await integration.uninstall()
            } else {
                try await integration.sync()
                if action == .connect {
                    try? LocalInstallation.skill(
                        "install",
                        binary: MacServiceHelperController.binary
                    )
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
            state = .connected
        }
    }
}

extension MacWorkspace {
    func monitorApprovals() {
        guard NSApp.isActive, coordinator?.locked == false else { return }
        approval.start(transport, enrollment: enrollment) { [weak self] in
            self?.coordinator?.settings()
        }
    }

    func updateT3(_ action: MacT3Integration.Action) async {
        guard !preview, !switching else { return }
        await t3Integration.perform(action, owner: transport, root: root)
    }
}
