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
        try await refreshServers()
        guard !joining, current == nil else { return }
        let owner = try await enrollment.automatic(known, device: "Meatbox for Mac")
        guard !joining, current == nil else { return }
        if let owner {
            try await activate(owner, setupOwned: true)
        } else if known.isEmpty {
            try await installLocal()
        }
    }

    func installLocal() async throws {
        guard !preview, !joining, !switching else { throw CancellationError() }
        if UserDefaults.standard.bool(forKey: "localServiceStopped") {
            message = "Start the local service in Settings to use this Mac."
            throw PairingProblem.unreachable
        }
        let local = try await LocalInstallation.install(helper: helper, enrollment: enrollment)
        try Task.checkCancellation()
        guard let local, !joining, local.matches(discoveredServers) else {
            message = helper.description
            throw PairingProblem.unreachable
        }
        try await activate(local, setupOwned: true)
    }

    private func refreshServers() async throws {
        var endpoints: [URL]
        var candidates: [ServerCandidate]
        repeat {
            endpoints = bonjour + t3Integration.discovered
            candidates = try await ServerDiscovery.discover(saved: accounts,
                                                            additionalEndpoints: endpoints)
        } while endpoints != bonjour + t3Integration.discovered
        discoveredServers = candidates
        if candidates.contains(where: \.pinConflict) {
            message = "A server’s signing key changed. Verify the server before connecting."
        }
    }

    func browse(_ updates: AsyncStream<[URL]>?) async {
        guard let updates else { return }
        for await endpoints in updates {
            bonjour = endpoints
            do {
                try await refreshServers()
            } catch { report(error) }
        }
    }
}
