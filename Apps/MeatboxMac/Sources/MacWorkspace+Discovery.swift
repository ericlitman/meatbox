import Foundation
import MeatboxCore

extension MacWorkspace {
    func verifyOwner() async {
        guard let transport else { return }
        let owner = try? await transport.sessionInfo()
        guard self.transport === transport else { return }
        setup.verified = owner == nil ? nil : current
    }

    func discover() async throws {
        await t3Integration.discover()
        let known = try await ServerDiscovery.discover(
            saved: accounts, additionalEndpoints: t3Integration.discovered
        )
        let scanning = !bonjour.isEmpty
        if !scanning {
            show(known)
        }
        async let chooser: Void = scanning ? refreshServers() : ()
        guard !joining, current == nil else { return try await chooser }
        let owner = try await enrollment.automatic(known, device: Self.deviceLabel)
        guard !joining, current == nil else { return try await chooser }
        if let owner {
            try await activate(owner, setupOwned: true)
        } else if known.isEmpty {
            try await installLocal(automatic: true)
        }
        try await chooser
    }

    func installLocal(automatic: Bool = false) async throws {
        guard !preview, !joining, !switching else { throw CancellationError() }
        if UserDefaults.standard.bool(forKey: "localServiceStopped") {
            message = "Start the local service in Settings to use this Mac."
            throw PairingProblem.unreachable
        }
        let local = try await LocalInstallation.install(helper: helper, enrollment: enrollment)
        if local != nil {
            let outcome = try await updateLocalCLI()
            if outcome == .updated || outcome == .current {
                try? await Task.detached {
                    try LocalInstallation.skill("install", binary: LocalInstallation.cliDestination)
                }.value
            }
        }
        try Task.checkCancellation()
        if automatic, current != nil {
            return
        }
        guard let local, !joining, local.matches(discoveredServers) else {
            message = helper.description
            throw PairingProblem.unreachable
        }
        try await activate(local, setupOwned: true)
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
