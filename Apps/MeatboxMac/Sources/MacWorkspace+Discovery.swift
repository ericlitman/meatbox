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
        let localReady = try await waitForLocalServiceIfRecovering(recoveringLocalData)
        guard !recoveringLocalData || !userIntervened else { return }
        await t3Integration.discover()
        let known = try await ServerDiscovery.discover(
            saved: accounts, additionalEndpoints: t3Integration.discovered
        )
        let scanning = !bonjour.isEmpty
        if !scanning {
            show(known)
        }
        async let chooser: Void = scanning ? refreshServers() : ()
        guard !userIntervened else { return try await chooser }
        let owner = try await enrollment.automatic(known, device: Self.deviceLabel)
        guard !userIntervened else { return try await chooser }
        if let owner {
            try await finishAutomaticDiscovery(owner, recoveringLocalData: recoveringLocalData)
        } else if recoveringLocalData {
            if !localReady, message == nil {
                message = UserDefaults.standard.bool(forKey: "localServiceStopped")
                    ? "Start the local service in Settings to use this Mac."
                    : helper.problemMessage
            }
            coordinator?.panel.visit(.setup)
        } else if known.isEmpty {
            try await installLocal(automatic: true)
        }
        try await chooser
    }

    private func waitForLocalServiceIfRecovering(_ recovering: Bool) async throws -> Bool {
        guard recovering else { return false }
        if helper.running {
            let status = try await helper.waitUntilReady()
            setLocalHealth(status)
            return status != nil
        }
        setLocalHealth(nil)
        return false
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
        if UserDefaults.standard.bool(forKey: "localServiceStopped") {
            message = "Start the local service in Settings to use this Mac."
            throw PairingProblem.unreachable
        }
        if !automatic, MacServiceHelperController.hasServerData {
            try await recoverLocalOnContinue()
            return
        }
        let local = try await LocalInstallation.install(helper: helper, enrollment: enrollment)
        if local != nil {
            try await installLocalCLI()
        }
        try Task.checkCancellation()
        if automatic, current != nil {
            return
        }
        guard let local, !joining, local.matches(discoveredServers) else {
            message = helper.problemMessage
            throw PairingProblem.unreachable
        }
        try await activate(local, setupOwned: true)
    }

    private func recoverLocalOnContinue() async throws {
        if !helper.running {
            let occupied = await MacServiceHelperController.isLoopbackPort7420Occupied()
            if occupied, await !helper.isOwnedServiceRunning() {
                helper.markExternal()
                message = helper.problemMessage
                throw PairingProblem.unreachable
            }
            await helper.start()
        }
        guard let status = try await helper.waitUntilReady() else {
            message = helper.problemMessage
            throw PairingProblem.unreachable
        }
        setLocalHealth(status)
        let known = try await ServerDiscovery.discover(
            saved: accounts, additionalEndpoints: t3Integration.discovered
        )
        show(known)
        var foundLocal = false
        for candidate in known where !candidate.pinConflict {
            guard await helper.serves(candidate.account) else { continue }
            foundLocal = true
            guard let owner = try await enrollment.signIn(
                candidate.account, among: known, device: Self.deviceLabel
            ) else { break }
            try await installPendingLocalCLI(for: owner)
            try await activate(owner, setupOwned: true)
            UserDefaults.standard.set(owner.id.stringValue, forKey: "managedAccount")
            return
        }
        if !foundLocal, message == nil {
            message = helper.problemMessage
        }
        throw PairingProblem.unreachable
    }

    private func refreshServers() async throws {
        let endpoints = bonjour + t3Integration.discovered
        let candidates = try await ServerDiscovery.discover(saved: accounts,
                                                            additionalEndpoints: endpoints)
        try Task.checkCancellation()
        guard endpoints == bonjour + t3Integration.discovered else { return }
        show(candidates)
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
            try await refreshServers()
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
