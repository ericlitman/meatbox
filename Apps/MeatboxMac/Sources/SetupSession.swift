import AppKit
import MeatboxCore
import Observation

struct SetupServer: Identifiable {
    enum Identity: Hashable {
        case install
        case account(AccountId, String)
    }

    let account: ServerAccount?
    let name: String
    let ready: Bool
    var isThisMac = false

    var id: Identity {
        guard let account else { return .install }
        return .account(account.id, account.key)
    }

    var location: String {
        isThisMac ? "On this Mac" : account?.endpoint.serverHost ?? ""
    }

    var status: String {
        if ready {
            return "Ready"
        }
        return account == nil ? "Install here" : "Approve on \(name)"
    }
}

@MainActor @Observable
final class SetupSession {
    var remote: RemoteOwnerClaim?
    unowned let workspace: MacWorkspace
    var step = SetupStep.launch
    var selected: SetupServer.ID?
    var verified: ServerAccount?
    var selection = ProjectSelection()
    var outcomes: [InstallationOutcome: [String]] = [:]
    var linkedHosts: [LinkedHost]?
    var showingCode = false
    var code: String?
    var approving: ServerAccount?
    var pairing = ""
    var address = ""
    var problem: String?
    var query = ""
    var pinned = false
    var skipped = false
    var intent = T3SetupIntent.connect
    private var operation: Task<Void, Never>?
    private var unsaved: ProjectSelection?
    #if DEBUG
        var fixtures: [SetupServer]?
    #endif

    init(workspace: MacWorkspace) {
        self.workspace = workspace
    }

    var busy: Bool {
        operation != nil
    }

    var servers: [SetupServer] {
        #if DEBUG
            if let fixtures {
                return fixtures
            }
        #endif
        let managed = UserDefaults.standard.string(forKey: "managedAccount")
        let discovered = workspace.discoveredServers.filter { !$0.pinConflict }.map(\.account)
        var seen = Set<SetupServer.ID>()
        var local: ServerAccount?
        var rows: [SetupServer] = []
        for account in workspace.accounts + discovered {
            guard seen.insert(.account(account.id, account.key)).inserted else { continue }
            if local == nil, managed == account.id.stringValue {
                local = account
            } else {
                rows.append(SetupServer(account: account, name: account.name,
                                        ready: verified == account))
            }
        }
        rows.append(SetupServer(account: local, name: "This Mac (\(MacWorkspace.hostName))",
                                ready: local != nil && local == verified, isThisMac: true))
        return rows
    }

    var choice: SetupServer? {
        let rows = servers
        if selected == .install {
            return rows.first(where: \.isThisMac)
        }
        if let selected {
            return rows.first { $0.id == selected }
        }
        if let current = workspace.current {
            return rows.first { $0.id == .account(current.id, current.key) }
        }
        return rows.first
    }

    func reset() {
        remote = nil
        cancel()
        selected = nil
        verified = nil
        showingCode = false
        step = .launch
        outcomes = [:]
        selection = ProjectSelection()
        unsaved = nil
        linkedHosts = nil
        intent = .connect
        approving = nil
        pairing = ""
        address = ""
        query = ""
        pinned = false
        skipped = false
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        problem = nil
        code = nil
    }

    func back() {
        guard step != .installing else { return }
        cancel()
        let choosingHost = step == .t3Approval && intent == .chooseServerHost
        step = step == .deviceApproval || choosingHost ? .otherHost : .launch
    }

    func lock() {
        showingCode = false
        if step == .deviceApproval || step == .t3Approval || step == .otherHost {
            back()
        }
    }

    func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, !workspace.preview else { return }
        problem = nil
        operation = Task {
            defer {
                if !Task.isCancelled {
                    operation = nil
                }
            }
            do {
                try await action()
            } catch {
                guard !Task.isCancelled else { return }
                if step == .installing {
                    step = intent == .editProjects ? .projects : .t3Approval
                }
                code = nil
                handle(error)
            }
        }
    }

    private func handle(_ error: Error) {
        switch error {
        case T3Error.reconnect:
            step = .t3Approval
        case T3Error.denied:
            problem = "Allow full access in T3 Code on this Mac."
        case T3Error.foreignEntry:
            problem = "Check existing Meatbox settings in T3 Code before installing."
        case T3Error.programInUse:
            problem = "Another Meatbox server on this host uses the same program."
        case is T3Error:
            problem = "Open T3 Code on this Mac and try again."
        case let failure as PairingProblem:
            problem = failure.message
        default:
            problem = error.localizedDescription
        }
    }
}

extension SetupSession {
    func connect(_ server: SetupServer, connectT3: Bool = true) {
        guard !busy else { return }
        intent = .connect
        selected = server.id
        if SetupFixtures.enabled {
            if connectT3 {
                step = .t3Approval
            } else {
                workspace.coordinator?.openInbox()
            }
            return
        }
        run { [self] in
            if server.isThisMac {
                try await workspace.bootstrap?.value
            } else {
                _ = await workspace.bootstrap?.result
            }
            try Task.checkCancellation()
            guard let target = choice,
                  target.id == server.id || server.id == .install && target.isThisMac
            else { throw PairingProblem.changed }
            if let account = target.account {
                try await connect(account)
            } else {
                try await workspace.installLocal()
            }
            if connectT3 {
                try await continueSetup(.connect)
            } else {
                approving = nil
                step = .launch
                workspace.coordinator?.openInbox()
            }
        }
    }

    private func connect(_ account: ServerAccount) async throws {
        guard account.matches(workspace.discoveredServers) else { throw PairingProblem.changed }
        if let saved = workspace.accounts.first(where: { $0.id == account.id }) {
            guard saved.key == account.key else { throw PairingProblem.changed }
            if workspace.current != saved {
                try await workspace.activate(saved, setupOwned: true)
            }
        } else {
            if let owner = try await workspace.enrollment.signIn(
                account, among: workspace.discoveredServers, device: MacWorkspace.deviceLabel
            ) {
                try await workspace.installPendingLocalCLI(for: owner)
                try await workspace.activate(owner, setupOwned: true)
            } else {
                approving = account
                step = .deviceApproval
                try await workspace
                    .requestApproval(account, setupOwned: true) { [weak self] value in
                        if !Task.isCancelled {
                            self?.code = value
                        }
                    }
                code = nil
            }
            await workspace.markManagedIfOwned(account)
        }
    }

    func inspect() {
        let input = pairing
        let serverAddress = address
        run { [self] in
            _ = await workspace.bootstrap?.result
            try Task.checkCancellation()
            if input.isEmpty {
                guard let url = URL(string: serverAddress) else { throw PairingProblem.address }
                let client = try HTTPInboxTransport(endpoint: url)
                let account = try await client.verifyIdentity()
                await client.stop()
                try Task.checkCancellation()
                guard try ServerDiscovery.matchesPins(account, saved: workspace.accounts) else {
                    throw PairingProblem.changed
                }
                try await connect(account)
            } else {
                let link = try PairingInvitation(input, server: serverAddress)
                let offer = try await link.inspect()
                try Task.checkCancellation()
                try await workspace.join(link, offer: offer, device: MacWorkspace.deviceLabel,
                                         setupOwned: true)
                workspace.finishPairing()
            }
            pairing = ""
            address = ""
            try await continueSetup(.connect)
        }
    }

    func useCode(_ account: ServerAccount) {
        if step == .deviceApproval {
            back()
        }
        address = account.endpoint.absoluteString
        pairing = ""
        step = .otherHost
    }

    func paste() {
        guard let value = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
        let visibleAddress = !link && !address.isEmpty
        pairing = value
        if link || visibleAddress {
            inspect()
        }
    }

    func begin(_ intent: T3SetupIntent) {
        if workspace.preview {
            step = intent == .editProjects ? .projects : .t3Approval
            return
        }
        run { [self] in try await continueSetup(intent) }
    }

    func continueSetup(_ intent: T3SetupIntent) async throws {
        try Task.checkCancellation()
        self.intent = intent
        let destination = try workspace.t3Integration.destination(
            for: intent, account: workspace.current?.id, root: workspace.root
        )
        if destination == .hosts {
            linkedHosts = try await workspace.t3Integration.linkedHosts()
            step = .otherHost
            return
        }
        guard let owner = workspace.transport, let current = workspace.current else {
            throw PairingProblem.unreachable
        }
        _ = try await owner.sessionInfo()
        try Task.checkCancellation()
        guard workspace.transport === owner else { throw PairingProblem.changed }
        let edits = verified == current ? unsaved : nil
        verified = current
        selected = servers.first { $0.account == current }?.id
        step = .t3Approval
        if destination == .picker {
            selection = try await workspace.t3Integration.projects(
                owner: owner, root: workspace.root, keeping: edits
            )
            unsaved = nil
            step = .projects
        } else {
            try await install(destination == .installAll ? ProjectSelection() : nil)
        }
    }

    func openOtherHost() {
        step = .otherHost
        problem = nil
        linkedHosts = nil
    }

    func loadHosts() async {
        guard !workspace.preview, linkedHosts == nil else { return }
        let hosts = try? await workspace.t3Integration.linkedHosts()
        if !Task.isCancelled, step == .otherHost {
            linkedHosts = hosts
        }
    }

    func authorize(copyCode: Bool) {
        if SetupFixtures.enabled {
            switch intent {
            case .chooseServerHost: step = .otherHost
            case .editProjects: step = .projects
            case .connect: step = .complete
            }
            return
        }
        run { [self] in
            try await workspace.t3Integration.authorize(copyCode: copyCode)
            try await continueSetup(intent)
        }
    }

    func install() {
        guard step == .projects, selection.canInstall, !busy else { return }
        if SetupFixtures.enabled {
            step = .complete
            return
        }
        let frozen = selection
        run { [self] in try await install(frozen) }
    }

    private func install(_ selection: ProjectSelection?) async throws {
        step = .installing
        guard let owner = workspace.transport, verified == workspace.current else {
            throw PairingProblem.changed
        }
        do {
            outcomes = try await workspace.t3Integration.install(
                selection, owner: owner, root: workspace.root
            )
        } catch T3Error.reconnect {
            if intent == .editProjects {
                unsaved = selection
            }
            throw T3Error.reconnect
        }
        step = .complete
    }
}
