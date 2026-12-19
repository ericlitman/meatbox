#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Testing

    @MainActor struct T3IntegrationTests {
        private let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)

        private func integration(_ record: String) throws -> T3Integration {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(component: "acct.json")
            try Data(record.utf8).write(to: file)
            let endpoint = try #require(URL(string: "http://127.0.0.1:9/mcp"))
            let server = T3Server(environmentId: "home", endpoint: endpoint, home: folder)
            let grant = T3Grant(environmentId: "home", issuer: server.issuer, clientId: "client",
                                token: "token", expiresAt: .distantFuture, revocation: endpoint)
            return try T3Integration(
                owner: HTTPInboxTransport(
                    endpoint: #require(URL(string: "https://example.invalid"))
                ),
                client: T3MCPClient(server: server, grant: grant), file: file
            )
        }

        @Test func deliveryGrantKeepsItsGenerationAcrossRestarts() throws {
            let endpoint = try #require(URL(string: "http://127.0.0.1:9/mcp"))
            let server = T3Server(environmentId: "home", endpoint: endpoint, home: folder)
            let grant = T3Grant(environmentId: "home", issuer: server.issuer, clientId: "client",
                                token: "synthetic", expiresAt: .distantFuture, revocation: endpoint)
            let saved = try JSONEncoder().encode(grant)
            let restored = try JSONDecoder().decode(T3Grant.self, from: saved)
            let data = try restored.deliveryData(for: server)
            let item = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(item["grantGeneration"] as? String == grant.grantGeneration?.uuidString)
            #expect(item["endpoint"] as? String == endpoint.absoluteString)
            #expect(item["expiresAt"] as? Int64 == Int64(grant.expiresAt.timeIntervalSince1970))
            #expect(item["token"] as? String == "synthetic")
            var legacy = restored
            legacy.grantGeneration = nil
            #expect(throws: T3Error.reconnect) { try legacy.deliveryData(for: server) }
        }

        @Test func outOfRangeExpiryIsRejected() throws {
            #expect(T3Authorization.expiry(in: 1e20) == nil)
            #expect(T3Authorization.expiry(in: 3600) != nil)
            let endpoint = try #require(URL(string: "http://127.0.0.1:9/mcp"))
            let server = T3Server(environmentId: "home", endpoint: endpoint, home: folder)
            let grant = T3Grant(environmentId: "home", issuer: server.issuer, clientId: "client",
                                token: "synthetic", expiresAt: Date(timeIntervalSince1970: 1e20),
                                revocation: endpoint)
            #expect(throws: T3Error.reconnect) { try grant.deliveryData(for: server) }
        }

        @Test func transportCompatibility() throws {
            for name in ["t3Thread", "webhook", "outboundConsumer"] {
                let data = try JSONEncoder().encode(name)
                #expect(try JSONDecoder().decode(Transport.self, from: data).rawValue == name)
            }
        }

        @Test func interruptedFirstInstallStaysRegistered() throws {
            let integration = try integration("""
            {"hosts":{},"selections":{},"projectRule":{"all":{"excluding":[]}},
             "projects":{"repositories":{},"instances":{},"applied":{},"knownIDs":["repo:a"]}}
            """)
            #expect(integration.registered)
            #expect(try T3Integration.installed(in: folder))
        }

        @Test func cleanUninstallForgetsSelections() async throws {
            let integration = try integration("""
            {"hosts":{},"selections":{"home":{"selected":{"_0":["a"]}}},
             "projectRule":{"selected":{"_0":["repo:a"]}},"labels":{"home":"host-a"},
             "projects":{"repositories":{},"instances":{},"applied":{},"knownIDs":["repo:a"]}}
            """)
            #expect(integration.registered)
            try await integration.uninstall()
            #expect(!integration.registered)
            #expect(try T3Record.load(folder.appending(component: "acct.json")).labels == nil)
            #expect(try !T3Integration.installed(in: folder))
        }
    }
#endif
