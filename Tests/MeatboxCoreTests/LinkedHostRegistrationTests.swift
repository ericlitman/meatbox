#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Testing

    extension LinkedHostSetupTests {
        private func integration() throws -> T3Integration {
            try T3Integration(owner: owner(url), client: client(url),
                              file: root.appending(path: "record.json"))
        }

        @Test(arguments: [
            (.init(id: "linked", access: "approval-required"), .restricted),
            (.init(id: "linked", status: "expired"), .awaitingAuthorization),
            (.init(id: "linked", access: nil), .awaitingAuthorization),
            (.init(id: "linked", status: "unreachable"), .offline),
        ] as [(LinkedHostPeer.Link, InstallationOutcome)])
        func failedRegistrationRecordsOnlyTheOutcome(
            link: LinkedHostPeer.Link, expected: InstallationOutcome
        ) async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            peer.withLock { $0.links = [link] }
            let integration = try integration()
            try await integration.sync()
            #expect(integration.outcomes == ["local": .configured, "linked": expected])
            #expect(integration.publishers["linked"] == nil)
            #expect(integration.publishers["local"] != nil)
            #expect(integration.pending == ["linked"])
            #expect(peer.withLock { $0.installations } == ["local"])
        }

        @Test func unlinkedHostRecordsOnlyOffline() async throws {
            defer { withExtendedLifetime(server) {} }
            defer { try? FileManager.default.removeItem(at: root) }
            peer.withLock { $0.links = ["linked"] }
            let linked = try integration()
            try await linked.sync()
            #expect(linked.outcomes["linked"] == .configured)
            peer.withLock { $0.links = [] }
            let unlinked = try integration()
            try await unlinked.sync()
            #expect(unlinked.outcomes["linked"] == .offline)
            #expect(unlinked.publishers["linked"] == nil)
            #expect(unlinked.pending.contains("linked"))
        }
    }
#endif
