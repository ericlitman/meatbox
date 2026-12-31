import Foundation
import MeatboxCore

extension MacWorkspace {
    func verifyOwner() async {
        guard let transport else { return }
        let owner = try? await transport.sessionInfo()
        guard self.transport === transport else { return }
        setup.verified = owner == nil ? nil : current
    }

    var userIntervened: Bool {
        joining || switching || current != nil
            || setup.inProgress
            || coordinator?.panel.surface.page == .pairing
    }

    func markManagedIfOwned(_ account: ServerAccount) async {
        if await helper.serves(account) {
            UserDefaults.standard.set(account.id.stringValue, forKey: "managedAccount")
        }
    }

    func discover(recoveringLocalData: Bool = false) async throws {
        let localReady = recoveringLocalData ? try await startLocalService() : false
        guard !recoveringLocalData || !userIntervened else { return }
        await t3Integration.discover()
        let known = try await ServerDiscovery.discover(
            saved: accounts, additionalEndpoints: t3Integration.discovered
        )
        let scanning = !bonjour.isEmpty
        if !scanning {
            show(known)
        }
        async let chooser = scanning ? refreshServers() : known
        guard !userIntervened else {
            _ = try await chooser
            return
        }
        var owner = localReady ? try await signInLocal(among: known) : nil
        if owner == nil {
            owner = try await enrollment.automatic(known, device: Self.deviceLabel)
        }
        guard !userIntervened else {
            _ = try await chooser
            return
        }
        if let owner {
            try await finishAutomaticDiscovery(owner, recoveringLocalData: recoveringLocalData)
        } else if recoveringLocalData {
            if !localReady, message == nil {
                message = localServiceProblem
            }
            coordinator?.panel.visit(.setup)
        } else if known.isEmpty {
            try await installLocal(automatic: true)
        }
        _ = try await chooser
    }

    private var localServiceStopped: Bool {
        UserDefaults.standard.bool(forKey: "localServiceStopped")
    }

    private var localServiceProblem: String {
        localServiceStopped
            ? "Start the local service in Settings to use this Mac."
            : helper.problemMessage
    }

    private func startLocalService() async throws -> Bool {
        setLocalHealth(nil)
        guard !localServiceStopped, helper.available, helper.state != .teardownTimedOut else {
            return false
        }
        if await !helper.isOwnedServiceRunning() {
            if try await LocalInstallation.initialize(enrollment) {
                await helper.start()
            } else if await !helper.isOwnedServiceRunning() {
                helper.markExternal()
                return false
            }
        }
        let status = try await helper.waitUntilReady()
        setLocalHealth(status)
        return status != nil
    }

    private func signInLocal(among known: [ServerCandidate]) async throws -> ServerAccount? {
        for candidate in known where !candidate.pinConflict {
            if await helper.serves(candidate.account) {
                return try await enrollment.signIn(
                    candidate.account, among: known, device: Self.deviceLabel
                )
            }
        }
        return nil
    }

    private func finishAutomaticDiscovery(
        _ owner: ServerAccount, recoveringLocalData: Bool
    ) async throws {
        let isLocal = if recoveringLocalData {
            await helper.serves(owner)
        } else {
            false
        }
        guard !userIntervened else { return }
        let pendingInstall = isLocal && (try? enrollment.hasPending(owner.id)) == true
        if pendingInstall {
            try await installLocalCLI()
            try Task.checkCancellation()
            guard !userIntervened else { return }
        }
        try await activate(owner, setupOwned: !isLocal || pendingInstall)
        if isLocal {
            UserDefaults.standard.set(owner.id.stringValue, forKey: "managedAccount")
            if !pendingInstall {
                await refresh()
            }
            let canNavigate = current == owner && !joining && !switching && !setup.inProgress
                && coordinator?.panel.surface.page != .pairing
            if canNavigate {
                coordinator?.panel.visit(pendingInstall ? .setup : .inbox)
            }
        } else if recoveringLocalData {
            coordinator?.panel.visit(.setup)
        }
    }

    func installLocal(automatic: Bool = false) async throws {
        guard !preview, !joining, !switching else { throw CancellationError() }
        guard try await startLocalService() else {
            message = localServiceProblem
            throw PairingProblem.unreachable
        }
        let local = try await signInLocal(among: refreshServers())
        if let local {
            try await installPendingLocalCLI(for: local)
        }
        try Task.checkCancellation()
        if automatic, current != nil {
            return
        }
        guard let local, !joining else { throw PairingProblem.unreachable }
        UserDefaults.standard.set(local.id.stringValue, forKey: "managedAccount")
        try await activate(local, setupOwned: true)
    }

    private func refreshServers() async throws -> [ServerCandidate] {
        let endpoints = bonjour + t3Integration.discovered
        let candidates = try await ServerDiscovery.discover(saved: accounts,
                                                            additionalEndpoints: endpoints)
        try Task.checkCancellation()
        if endpoints == bonjour + t3Integration.discovered {
            show(candidates)
        }
        return candidates
    }

    private func show(_ candidates: [ServerCandidate]) {
        discoveredServers = candidates
        if candidates.contains(where: \.pinConflict) {
            message = "A server’s signing key changed. Verify the server before connecting."
        }
    }

    func browse(body: NotchGeometry.Body, choosingSetupServer: Bool) async {
        guard !Task.isCancelled, ServerDiscovery.shouldBrowseBonjour(
            body: body, choosingSetupServer: choosingSetupServer, preview: preview
        ) else { return }
        bonjour = []
        await ServerDiscovery.browseBonjour(
            body: body, choosingSetupServer: choosingSetupServer, preview: preview
        ) { endpoints in
            await self.apply(endpoints)
        }
    }

    private func apply(_ endpoints: [URL]) async {
        guard !Task.isCancelled else { return }
        bonjour = endpoints
        do {
            _ = try await refreshServers()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            report(error)
        }
    }

    func report(_ error: any Error) {
        if error is URLError {
            return
        }
        if error as? InboxError == .serverUpdateRequired {
            if store?.failure != .serverUpdateRequired {
                message = SyncFailure.serverUpdateRequired.recovery
            }
            return
        }
        message = error.localizedDescription
    }
}
