import Foundation
import MeatboxCore
import os

extension MacWorkspace {
    func verifyOwner() async {
        guard let transport else { return }
        let owner = try? await transport.sessionInfo()
        guard self.transport === transport else { return }
        setup.verified = owner == nil ? nil : current
    }

    func discover() async throws {
        let endpoints = await t3Integration.discover()
        let known = try await ServerDiscovery.discover(
            saved: accounts, additionalEndpoints: endpoints
        )
        if discoveryGeneration == 0 {
            show(known)
        }
        guard !joining, current == nil else { return }
        let owner = try await enrollment.automatic(known, device: "Meatbox for Mac")
        guard !joining, current == nil else { return }
        if let owner {
            try await activate(owner, setupOwned: true)
        } else if known.isEmpty {
            try await installLocal(automatic: true)
        }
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

    private func show(_ candidates: [ServerCandidate]) {
        discoveredServers = candidates
        if candidates.contains(where: \.pinConflict) {
            message = "A server’s signing key changed. Verify the server before connecting."
        }
    }

    func runServerDiscovery(body: NotchGeometry.Body, choosingSetupServer: Bool) async {
        guard !Task.isCancelled, ServerDiscovery.shouldBrowseBonjour(
            body: body, choosingSetupServer: choosingSetupServer, preview: preview
        ) else { return }
        let reopening = discoveryGeneration > 0
        discoveryGeneration += 1
        let generation = discoveryGeneration
        bonjour = []
        if reopening, !joining {
            discoveredServers = []
        }
        chooserRefresh?.cancel()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        await withTaskCancellationHandler {
            async let initial: Void = refreshOnEntry(generation: generation, cancelled: cancelled)
            await ServerDiscovery.browseBonjour(
                body: body, choosingSetupServer: choosingSetupServer, preview: preview
            ) { endpoints in
                await self.applyBonjour(endpoints, generation: generation, cancelled: cancelled)
            }
            await initial
            if publishing(generation, cancelled) {
                await chooserRefresh?.value
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Task { @MainActor [weak self] in
                guard let self, discoveryGeneration == generation else { return }
                chooserRefresh?.cancel()
            }
        }
    }

    private func publishing(_ generation: Int, _ cancelled: OSAllocatedUnfairLock<Bool>) -> Bool {
        !Task.isCancelled && !cancelled.withLock { $0 } && discoveryGeneration == generation
    }

    private func refreshOnEntry(generation: Int, cancelled: OSAllocatedUnfairLock<Bool>) async {
        await t3Integration.discover()
        refreshChooser(generation: generation, cancelled: cancelled)
    }

    private func applyBonjour(
        _ endpoints: [URL], generation: Int, cancelled: OSAllocatedUnfairLock<Bool>
    ) {
        guard publishing(generation, cancelled) else { return }
        bonjour = endpoints
        refreshChooser(generation: generation, cancelled: cancelled)
    }

    private func refreshChooser(generation: Int, cancelled: OSAllocatedUnfairLock<Bool>) {
        guard publishing(generation, cancelled) else { return }
        chooserRefresh?.cancel()
        chooserRefresh = Task {
            let endpoints = bonjour + t3Integration.discovered
            do {
                let candidates = try await ServerDiscovery.discover(
                    saved: accounts, additionalEndpoints: endpoints
                )
                guard publishing(generation, cancelled),
                      endpoints == bonjour + t3Integration.discovered else { return }
                show(candidates)
            } catch {
                guard publishing(generation, cancelled) else { return }
                report(error)
            }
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
        message = String(describing: error)
    }
}
