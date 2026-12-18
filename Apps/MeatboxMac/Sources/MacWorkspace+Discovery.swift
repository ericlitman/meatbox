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
        let owner = try await enrollment.automatic(known, device: "Meatbox for Mac")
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
        guard endpoints == bonjour + t3Integration.discovered else { return }
        show(candidates)
    }

    private func show(_ candidates: [ServerCandidate]) {
        discoveredServers = candidates
        if candidates.contains(where: \.pinConflict) {
            message = "A server’s signing key changed. Verify the server before connecting."
        }
    }

    func runServerDiscovery(body: NotchGeometry.Body, choosingSetupServer: Bool) async {
        guard ServerDiscovery.shouldBrowseBonjour(
            body: body, choosingSetupServer: choosingSetupServer, preview: preview
        ) else { return }
        discoveryGeneration += 1
        let generation = discoveryGeneration
        defer {
            if discoveryGeneration == generation {
                bonjour = []
            }
        }
        async let initial: Void = refreshOnEntry(generation: generation)
        await ServerDiscovery.browseBonjour(
            body: body, choosingSetupServer: choosingSetupServer, preview: preview
        ) { endpoints in
            await self.applyBonjour(endpoints, generation: generation)
        }
        await initial
    }

    private func refreshOnEntry(generation: Int) async {
        await t3Integration.discover()
        guard !Task.isCancelled, discoveryGeneration == generation else { return }
        await refreshDiscoveredServers()
    }

    private func applyBonjour(_ endpoints: [URL], generation: Int) async {
        guard !Task.isCancelled, discoveryGeneration == generation else { return }
        bonjour = endpoints
        await refreshDiscoveredServers()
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
        message = String(describing: error)
    }

    private func refreshDiscoveredServers() async {
        do {
            try await refreshServers()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            report(error)
        }
    }
}
