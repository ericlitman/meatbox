#if os(macOS)
    import Foundation

    public enum T3Error: Error, Equatable {
        case absent, stopped, mismatch, unreachable, invalidResponse, reconnect, denied
        case foreignEntry, remoteLoopback, incompleteScan, expiredLink, restrictedLink
        case programInUse
    }

    public struct T3Server: Sendable {
        public let environmentId: String
        public let endpoint: URL
        public let home: URL

        public var issuer: String {
            String(endpoint.absoluteString.dropLast("/mcp".count))
        }

        public var linkedEnvironments: URL {
            get throws { try address("/settings/connections#linked-environments") }
        }

        func address(_ path: String) throws -> URL {
            guard let url = URL(string: issuer + path) else { throw T3Error.mismatch }
            return url
        }

        public static func loopback(_ url: URL) -> Bool {
            guard let host = url.host()?.lowercased() else { return false }
            if ["localhost", "localhost.", "[::1]", "::1"].contains(host) {
                return true
            }
            var address = in_addr()
            return inet_aton(host, &address) != 0 && UInt32(bigEndian: address.s_addr) >> 24 == 127
        }

        static func valid(_ url: URL) -> Bool {
            url.host()?.isEmpty == false && url.user == nil && url.password == nil
                && url.query == nil && url.fragment == nil
                && (url.scheme == "https" || url.scheme == "http" && loopback(url))
        }
    }

    public enum T3Discovery {
        public static var home: URL {
            if let path = ProcessInfo.processInfo.environment["T3CODE_HOME"], !path.isEmpty {
                return URL(filePath: path)
            }
            return URL.homeDirectory.appending(path: ".t3")
        }

        private static func activeRuntime(_ home: URL) -> String? {
            struct State: Decodable {
                let activeVersion: String?
            }
            let file = home.appending(path: "runtime/service-state.json")
            guard
                let data = try? Data(contentsOf: file),
                let version = try? JSONDecoder().decode(State.self, from: data).activeVersion,
                !version.isEmpty,
                !version.contains("/"),
                version != ".",
                version != ".."
            else { return nil }
            return home.appending(path: "runtime/versions").appending(component: version).path
        }

        private static func searchPath(home: URL, existing: String?) -> String {
            var directories = existing?.split(separator: ":").map(String.init) ?? []
            directories.append(home.appending(path: "bin").path)
            if let runtime = activeRuntime(home) {
                directories.append(runtime)
            }
            directories.append(contentsOf: [
                URL.homeDirectory.appending(path: ".local/bin").path,
                "/opt/homebrew/bin",
                "/usr/local/bin",
            ])
            return directories.joined(separator: ":")
        }

        public static func command(
            _ arguments: [String],
            home: URL,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) async throws -> JSONValue {
            try await Task.detached {
                let task = Process()
                let output = Pipe()
                task.executableURL = URL(filePath: "/usr/bin/env")
                task.arguments = ["t3"] + arguments
                var childEnvironment = environment
                childEnvironment["T3CODE_HOME"] = home.path
                childEnvironment["PATH"] = searchPath(home: home, existing: environment["PATH"])
                task.environment = childEnvironment
                task.standardOutput = output
                task.standardError = FileHandle.nullDevice
                try task.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                if task.terminationStatus == 127 {
                    throw T3Error.absent
                }
                guard task.terminationStatus == 0 else { throw T3Error.unreachable }
                return try JSONDecoder().decode(JSONValue.self, from: data)
            }.value
        }

        private static func runtime(_ home: URL, failure: Error) throws -> URL {
            struct Runtime: Decodable {
                let pid: Int32
                let origin: URL
            }
            let path = home.appending(path: "userdata/server-runtime.json")
            guard let data = try? Data(contentsOf: path) else { throw failure }
            let info = try JSONDecoder().decode(Runtime.self, from: data)
            guard
                info.pid > 0,
                kill(info.pid, 0) == 0 || errno == EPERM else { throw T3Error.stopped }
            return info.origin.appending(path: "mcp")
        }

        private static func loopbackEndpoint(for endpoint: URL, home: URL) -> URL? {
            guard
                T3Server.valid(endpoint),
                endpoint.path == "/mcp",
                !T3Server.loopback(endpoint),
                let local = try? runtime(home, failure: T3Error.stopped),
                T3Server.loopback(local)
            else { return nil }
            return local
        }

        public static func discover(
            home: URL = home,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) async throws -> T3Server {
            let candidate: URL
            let connect: Bool
            do {
                let result = try await command(
                    ["mcp", "url", "--json"],
                    home: home,
                    environment: environment
                )
                guard let raw = result["url"]?.string, let url = URL(string: raw) else {
                    throw T3Error.invalidResponse
                }
                candidate = url
                connect = result["connect"] == .bool(true)
            } catch {
                candidate = try runtime(home, failure: error)
                connect = false
            }
            let file = home.appending(path: "userdata/environment-id")
            let expected = try? String(contentsOf: file, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let pinned = connect && expected != nil
            let endpoint = pinned
                ? loopbackEndpoint(for: candidate, home: home) ?? candidate
                : candidate
            guard T3Server.valid(endpoint), endpoint.path == "/mcp" else { throw T3Error.mismatch }
            let descriptor = endpoint.deletingLastPathComponent()
                .appending(path: ".well-known/t3/environment")
            let info = try await fetch(URLRequest(url: descriptor))
            guard let identifier = info["environmentId"]?.string, !identifier.isEmpty else {
                throw T3Error.invalidResponse
            }
            if let expected, expected != identifier {
                throw T3Error.mismatch
            }
            return T3Server(environmentId: identifier, endpoint: endpoint, home: home)
        }

        static func fetch(_ request: URLRequest) async throws -> JSONValue {
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(
                    for: request,
                    delegate: TransferDelegate()
                )
            } catch { throw T3Error.unreachable }
            try validate(response)
            return try data.isEmpty ? .null : JSONDecoder().decode(JSONValue.self, from: data)
        }

        static func validate(_ response: URLResponse) throws {
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200, 201, 202, 204: return
            case 401: throw T3Error.reconnect
            case 403: throw T3Error.denied
            default: throw T3Error.invalidResponse
            }
        }
    }

    extension T3Integration {
        static func allHosts(_ client: T3MCPClient) async throws -> [String: JSONValue] {
            let local = client.server.environmentId
            let current = try await client.call("t3_environment_read")
            guard current["environmentId"] == .string(local) else { throw T3Error.mismatch }
            var hosts = [local: current]
            let result = try await client.call("t3_environment_links")
            for link in try result.items("links") {
                let identifier = try link.required("environmentId")
                if identifier != local {
                    hosts[identifier] = link
                }
            }
            return hosts
        }

        public static func environments(_ client: T3MCPClient) async throws -> [String: JSONValue] {
            try await allHosts(client).filter {
                $0.key == client.server.environmentId || $0.value["status"] == .string("reachable")
            }
        }

        static func scanProjects(
            _ client: T3MCPClient
        ) async throws -> [String: [String: JSONValue]] {
            var items: [String: [String: JSONValue]] = [:]
            for (host, info) in try await environments(client) {
                let local = host == client.server.environmentId
                guard local || info["access"] == .string("full-access") else { continue }
                do {
                    items[host] = try await T3ProjectSync.scan(client, environment: host)
                } catch where !local {
                    try Task.checkCancellation()
                    if error as? T3Error == .reconnect {
                        throw error
                    }
                }
            }
            try Task.checkCancellation()
            return items
        }

        public static func endpoints(_ client: T3MCPClient) async throws -> [URL] {
            var urls = Set<URL>()
            for host in try await environments(client).keys {
                let result = try? await client.call(
                    "t3_mcp_servers_read",
                    ["environmentId": .string(host)]
                )
                guard
                    let raw = result?["servers"]?["meatbox"]?["url"]?.string,
                    let url = URL(string: raw), url.lastPathComponent == "mcp",
                    host == client.server.environmentId || !T3Server.loopback(url),
                    let endpoint = try? EndpointMigration
                    .normalized(url.deletingLastPathComponent())
                else { continue }
                urls.insert(endpoint)
            }
            return Array(urls)
        }

        func checkRemote(_ host: String, info: JSONValue?, endpoint: URL) async throws {
            if info?["status"] == .string("expired") {
                throw T3Error.expiredLink
            }
            guard info?["status"] == .string("reachable") else { throw T3Error.unreachable }
            guard let access = info?["access"]?.string else { throw T3Error.expiredLink }
            guard access == "full-access" else { throw T3Error.restrictedLink }
            guard !T3Server.loopback(endpoint) else { throw T3Error.remoteLoopback }
            let result = try await client.call(
                "t3_environment_read",
                ["environmentId": .string(host)]
            )
            guard result["environmentId"] == .string(host) else { throw T3Error.mismatch }
        }
    }
#endif
