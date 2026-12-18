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
             "projectRule":{"selected":{"_0":["repo:a"]}},
             "projects":{"repositories":{},"instances":{},"applied":{},"knownIDs":["repo:a"]}}
            """)
            #expect(integration.registered)
            try await integration.uninstall()
            #expect(!integration.registered)
            #expect(try !T3Integration.installed(in: folder))
        }
    }
#endif
