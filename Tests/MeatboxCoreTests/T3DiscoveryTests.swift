#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Testing

    struct T3DiscoveryTests {
        private static let minimalPath = "/usr/bin:/bin:/usr/sbin:/sbin"

        private func shellQuote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        private func writeFakeCLI(
            in directory: URL,
            log: URL,
            output: String,
            exitCode: Int = 0
        ) throws {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let script = directory.appending(component: "t3")
            let body = """
            #!/bin/sh
            printf '%s|%s\\n' "$*" "$T3CODE_HOME" >> \(shellQuote(log.path))
            printf '%s\\n' \(shellQuote(output))
            exit \(exitCode)
            """
            try Data(body.utf8).write(to: script)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: script.path
            )
        }

        private func writeFile(_ content: String, to url: URL) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: url)
        }

        private func readLog(_ url: URL) throws -> String {
            try String(contentsOf: url, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private func environmentServer(id: String) throws -> RoutingServer {
            let body = #"{"environmentId":"\#(id)"}"#
            return try RoutingServer { line in
                guard line.hasPrefix("GET /.well-known/t3/environment ") else { return nil }
                return "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                    + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
            }
        }

        @Test func commandFindsHomeBinUnderMinimalPath() async throws {
            let root = testDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let home = root.appending(component: "t3-home")
            let log = root.appending(component: "cli.log")
            try writeFakeCLI(
                in: home.appending(component: "bin"),
                log: log,
                output: #"{"credential":"synthetic-code"}"#
            )
            let arguments = ["auth", "pairing", "create", "--ttl", "2m", "--json"]
            let result = try await T3Discovery.command(
                arguments,
                home: home,
                environment: ["PATH": Self.minimalPath]
            )
            #expect(result["credential"] == .string("synthetic-code"))
            #expect(try readLog(log) == "\(arguments.joined(separator: " "))|\(home.path)")
        }

        @Test func commandFindsActiveRuntimeVersionUnderMinimalPath() async throws {
            let root = testDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let home = root.appending(component: "t3-home")
            let log = root.appending(component: "cli.log")
            let version = "0.1.0-synthetic"
            try writeFile(
                #"{"protocol":3,"activeVersion":"\#(version)"}"#,
                to: home.appending(path: "runtime/service-state.json")
            )
            try writeFakeCLI(
                in: home.appending(path: "runtime/versions").appending(component: version),
                log: log,
                output: #"{"source":"runtime"}"#
            )
            let result = try await T3Discovery.command(
                ["mcp", "url", "--json"],
                home: home,
                environment: ["PATH": Self.minimalPath]
            )
            #expect(result["source"] == .string("runtime"))
            #expect(try readLog(log) == "mcp url --json|\(home.path)")
        }

        @Test func commandPrefersExistingPathEntryOverHomeBin() async throws {
            let root = testDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let home = root.appending(component: "t3-home")
            let pathBin = root.appending(component: "path-bin")
            let log = root.appending(component: "cli.log")
            try writeFakeCLI(in: pathBin, log: log, output: #"{"source":"path"}"#)
            try writeFakeCLI(
                in: home.appending(component: "bin"),
                log: log,
                output: #"{"source":"home"}"#
            )
            let result = try await T3Discovery.command(
                ["mcp", "url", "--json"],
                home: home,
                environment: ["PATH": "\(pathBin.path):\(Self.minimalPath)"]
            )
            #expect(result["source"] == .string("path"))
            #expect(try readLog(log) == "mcp url --json|\(home.path)")
        }

        @Test func commandMapsExit127ToAbsent() async throws {
            let root = testDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let home = root.appending(component: "t3-home")
            let log = root.appending(component: "cli.log")
            try writeFakeCLI(
                in: home.appending(component: "bin"),
                log: log,
                output: "",
                exitCode: 127
            )
            await #expect(throws: T3Error.absent) {
                _ = try await T3Discovery.command(
                    ["mcp", "url", "--json"],
                    home: home,
                    environment: ["PATH": Self.minimalPath]
                )
            }
            #expect(try readLog(log) == "mcp url --json|\(home.path)")
        }

        @Test func discoverPrefersLoopbackForConnectWhenEnvironmentIdMatches() async throws {
            let root = testDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let home = root.appending(component: "t3-home")
            let log = root.appending(component: "cli.log")
            let server = try environmentServer(id: "synthetic-env")
            defer { withExtendedLifetime(server) {} }
            let origin = try await server.start()
            try writeFakeCLI(
                in: home.appending(component: "bin"),
                log: log,
                output: #"{"url":"https://relay.example.invalid/mcp","connect":true}"#
            )
            try writeFile(
                #"{"pid":\#(getpid()),"origin":"\#(origin.absoluteString)"}"#,
                to: home.appending(path: "userdata/server-runtime.json")
            )
            try writeFile("synthetic-env", to: home.appending(path: "userdata/environment-id"))

            let discovered = try await T3Discovery.discover(
                home: home,
                environment: ["PATH": Self.minimalPath]
            )
            #expect(discovered.endpoint == origin.appending(path: "mcp"))
            #expect(T3Server.loopback(discovered.endpoint))
            #expect(discovered.environmentId == "synthetic-env")
            #expect(try readLog(log) == "mcp url --json|\(home.path)")
        }

        @Test func discoverThrowsMismatchForConnectWhenEnvironmentIdDiffers() async throws {
            let root = testDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let home = root.appending(component: "t3-home")
            let log = root.appending(component: "cli.log")
            let server = try environmentServer(id: "synthetic-env")
            defer { withExtendedLifetime(server) {} }
            let origin = try await server.start()
            try writeFakeCLI(
                in: home.appending(component: "bin"),
                log: log,
                output: #"{"url":"https://relay.example.invalid/mcp","connect":true}"#
            )
            try writeFile(
                #"{"pid":\#(getpid()),"origin":"\#(origin.absoluteString)"}"#,
                to: home.appending(path: "userdata/server-runtime.json")
            )
            try writeFile("other-env", to: home.appending(path: "userdata/environment-id"))

            await #expect(throws: T3Error.mismatch) {
                _ = try await T3Discovery.discover(
                    home: home,
                    environment: ["PATH": Self.minimalPath]
                )
            }
            #expect(try readLog(log) == "mcp url --json|\(home.path)")
        }
    }
#endif
