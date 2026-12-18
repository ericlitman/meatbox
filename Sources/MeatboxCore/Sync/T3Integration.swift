#if os(macOS)
    import CryptoKit
    import Foundation

    struct T3Host: Codable {
        let installation: String
        let credential: String
        var entries: [String: String] = [:]
        var tasks: [String: Set<String>] = [:]
        var revoked = false
    }

    private struct T3Record: Codable {
        var hosts: [String: T3Host] = [:]
        var projects = T3ProjectSync()
        var selections: [String: T3Selection] = [:]
        var projectRule: T3Selection?

        static func load(_ file: URL) throws -> Self {
            if FileManager.default.fileExists(atPath: file.path) {
                try JSONDecoder().decode(T3Record.self, from: Data(contentsOf: file))
            } else {
                T3Record()
            }
        }

        func save(_ file: URL) throws {
            let folder = file.deletingLastPathComponent()
            let manager = FileManager.default
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let temp = folder.appending(component: UUID().uuidString)
            let data = try JSONEncoder().encode(self)
            guard
                manager.createFile(
                    atPath: temp.path,
                    contents: data,
                    attributes: [.posixPermissions: 0o600]
                )
            else { throw CocoaError(.fileWriteUnknown) }
            defer { try? manager.removeItem(at: temp) }
            if manager.fileExists(atPath: file.path) {
                _ = try manager.replaceItemAt(
                    file,
                    withItemAt: temp,
                    options: .usingNewMetadataOnly
                )
            } else {
                try manager.moveItem(at: temp, to: file)
            }
        }
    }

    @MainActor public final class T3Integration {
        public private(set) var outcomes: [String: InstallationOutcome] = [:]
        public private(set) var names: [String: String] = [:]
        let owner: HTTPInboxTransport
        let client: T3MCPClient
        let file: URL
        private var record: T3Record
        public private(set) var pending: Set<String> = []

        public init(owner: HTTPInboxTransport, client: T3MCPClient, file: URL) throws {
            self.owner = owner
            self.client = client
            self.file = file
            record = try T3Record.load(file)
        }

        private func save() throws {
            try record.save(file)
        }

        public func inventory() async throws -> ProjectSelection {
            var items: [String: [String: JSONValue]] = [:]
            let server = client.server
            for (host, info) in try await Self.environments(client) {
                if host == server.environmentId {
                    items[host] = try await T3ProjectSync.scan(client, environment: host)
                } else if info["access"] == .string("full-access") {
                    items[host] = try? await T3ProjectSync.scan(client, environment: host)
                }
            }
            try Task.checkCancellation()
            return try ProjectSelection(inventory: items, local: server.environmentId,
                                        home: server.home,
                                        rule: record.projectRule ?? .all(excluding: []))
        }

        public func sync(_ selection: ProjectSelection) async throws {
            record.projectRule = selection.rule
            try await sync([:])
        }

        public func sync(_ selections: [String: T3Selection] = [:]) async throws {
            let capabilities = try await client.call("orchestrator_capabilities")
            guard capabilities["runtimeMode"] == .string("full-access")
            else { throw T3Error.denied }
            let hosts = try await Self.allHosts(client)
            let endpoint = try await owner.sessionInfo().publicUrl
            pending = Set(record.hosts.keys).subtracting(hosts.keys)
            outcomes = Dictionary(uniqueKeysWithValues: pending.map { ($0, .offline) })
            names = hosts.mapValues { $0["label"]?.string ?? "" }
            names[client.server.environmentId] = "This Mac"
            if !selections.isEmpty {
                record.projectRule = nil
            }
            try Task.checkCancellation()
            try save()
            for host in hosts.keys.sorted() {
                try Task.checkCancellation()
                do {
                    if host != client.server.environmentId {
                        try await checkRemote(host, info: hosts[host], endpoint: endpoint)
                    }
                    let selection = selections[host] ?? record
                        .selections[host] ?? .all(excluding: [])
                    try await reconcile(host, endpoint: endpoint, selection: selection)
                    outcomes[host] = .configured
                } catch {
                    try Task.checkCancellation()
                    pending.insert(host)
                    switch error {
                    case T3Error.reconnect,
                         T3Error.expiredLink: outcomes[host] = .awaitingAuthorization
                    case T3Error.denied, T3Error.remoteLoopback: outcomes[host] = .restricted
                    case T3Error.unreachable, is URLError: outcomes[host] = .offline
                    default: outcomes[host] = .failed
                    }
                    if host == client.server.environmentId || error as? T3Error == .reconnect {
                        throw error
                    }
                }
            }
        }

        private func syncProjects(
            _ items: [String: JSONValue], host: String, selection: T3Selection
        ) async throws -> [String: String] {
            var projects = record.projects
            let home = host == client.server.environmentId ? client.server.home : nil
            let mapped: [String: String]
            do {
                mapped = try await projects.sync(
                    items,
                    environment: host,
                    home: home,
                    selection: selection,
                    owner: owner
                )
            } catch {
                record.projects = projects
                try save()
                throw error
            }
            record.projects = projects
            try save()
            return mapped
        }

        func reconcile(_ host: String, endpoint: URL, selection: T3Selection) async throws {
            let items = try await T3ProjectSync.scan(client, environment: host)
            let selection = record.projectRule?.instances(items, host: host) ?? selection
            record.selections[host] = selection
            let mapped = try await syncProjects(items, host: host, selection: selection)
            let scope = try JSONValue.object([
                "environmentId": .string(host),
                "projects": JSONValue(encoding: mapped),
            ])
            let url = endpoint.appending(path: "mcp").absoluteString
            var header = try await provision(host, scope: scope, url: url)
            let allowed = Set(mapped.keys)
            var keep = Set<String>()
            switch selection {
            case .all:
                keep = Set(items.keys).subtracting(allowed)
                if record.hosts[host]?.entries[""] == nil {
                    try await change(host, "", server: server(url, header, enabled: false))
                    header = try await read(host, "")["headers"]?["Authorization"] ?? header
                }
                for project in keep.sorted() {
                    try await change(host, project, server: .object(["enabled": .bool(false)]))
                }
            case .selected:
                keep = allowed
                for project in keep.sorted() {
                    try await change(host, project, server: server(url, header, enabled: true))
                }
            }
            let prior = record.hosts[host]?.entries ?? [:]
            for project in prior.keys.sorted() where !project.isEmpty && !keep.contains(project) {
                if items[project] == nil {
                    record.hosts[host]?.entries[project] = nil
                    try save()
                } else {
                    try await change(host, project, server: .null)
                }
            }
            switch selection {
            case .all: try await change(host, "", server: server(url, header, enabled: true))
            case .selected: try await change(host, "", server: .null)
            }
        }

        private func server(_ url: String, _ header: JSONValue, enabled: Bool) -> JSONValue {
            .object(["url": .string(url), "enabled": .bool(enabled),
                     "headers": .object(["Authorization": header])])
        }

        private func provision(
            _ host: String,
            scope: JSONValue,
            url: String
        ) async throws -> JSONValue {
            let root = "t3/installations"
            let response: JSONValue
            if let prior = record.hosts[host], !prior.revoked {
                let path = root + "/" + prior.installation
                _ = try await owner.t3(path, method: "PUT", body: scope)
                for project in prior.entries.keys.sorted() {
                    let value = try await read(host, project)
                    guard
                        try Self.fingerprint(value) == prior.entries[project],
                        let header = value["headers"]?["Authorization"],
                        value["url"] == .string(url) || header.string != nil
                    else { continue }
                    return header
                }
                response = try await owner.t3(path + "/rotate", method: "POST", body: .object([:]))
            } else {
                guard try await read(host, "") == .null else { throw T3Error.foreignEntry }
                response = try await owner.t3(root, method: "POST", body: scope)
                record.hosts[host] = try T3Host(
                    installation: response.required("installationId"),
                    credential: response.required("credentialId")
                )
                try save()
            }
            return try .string("Bearer " + response.required("token"))
        }

        private func arguments(_ host: String, _ project: String) -> [String: JSONValue] {
            var args = ["environmentId": JSONValue.string(host)]
            if !project.isEmpty {
                args["projectId"] = .string(project)
            }
            return args
        }

        private func read(_ host: String, _ project: String) async throws -> JSONValue {
            let result = try await client.call("t3_mcp_servers_read", arguments(host, project))
            guard case let .object(servers) = result["servers"]
            else { throw T3Error.invalidResponse }
            return servers["meatbox"] ?? .null
        }

        private static func fingerprint(_ value: JSONValue) throws -> String {
            try SHA256.hash(data: Data(value.canonicalJSON().utf8)).hex
        }

        private func change(_ host: String, _ project: String, server: JSONValue) async throws {
            let current = try await read(host, project)
            let prior = record.hosts[host]?.entries[project]
            if current == .null && server == .null {
                record.hosts[host]?.entries[project] = nil
                try save()
                return
            }
            let actual = try Self.fingerprint(current)
            guard prior == actual || (prior == nil && current == .null) else {
                throw T3Error.foreignEntry
            }
            if current == server {
                return
            }
            let stored = JSONValue.object(["stored": .bool(true)])
            let reused = [current, server].allSatisfy { $0["headers"]?["Authorization"] == stored }
            if reused, server["url"] != current["url"] {
                throw T3Error.foreignEntry
            }
            var args = arguments(host, project)
            args["name"] = .string("meatbox")
            args["server"] = server
            _ = try await client.call("t3_mcp_server_update", args)
            let saved = try await read(host, project)
            let protected = saved["headers"]?["Authorization"] == stored
            let masked = self.server(server["url"]?.string ?? "", stored,
                                     enabled: server["enabled"] == .bool(true))
            guard saved == server || protected && saved == masked else { throw T3Error.mismatch }
            record.hosts[host]?.entries[project] = try saved == .null ? nil : Self
                .fingerprint(saved)
            try save()
        }
    }

    public extension T3Integration {
        static func revoke(owner: HTTPInboxTransport, file: URL) async throws -> Set<String> {
            var record = try T3Record.load(file)
            for (host, prior) in record.hosts where !prior.revoked {
                _ = try await owner.t3(
                    "credentials/" + prior.credential + "/revoke",
                    method: "POST", body: .object([:])
                )
                let tasks = try await owner.t3("t3/installations/" + prior.installation + "/tasks")
                guard case let .object(items) = tasks else { throw T3Error.invalidResponse }
                record.hosts[host]?.tasks = try items.mapValues(taskFingerprints)
                record.hosts[host]?.revoked = true
                try record.save(file)
            }
            return Set(record.hosts.keys)
        }

        var registered: Bool {
            !record.hosts.isEmpty
        }

        var needsCleanup: Bool {
            record.hosts.values.contains(where: \.revoked)
        }

        static func installed(in folder: URL) throws -> Bool {
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
                .contains { try !T3Record.load($0).hosts.isEmpty }
        }

        private static func taskFingerprints(_ task: JSONValue) throws -> Set<String> {
            guard case var .object(fields) = task else { throw T3Error.invalidResponse }
            if task["projectId"]?.string != nil {
                return try [fingerprint(task)]
            }
            fields["projectIds"] = nil
            return try Set(task.items("projectIds").map { project in
                guard project.string != nil else { throw T3Error.invalidResponse }
                fields["projectId"] = project
                return try fingerprint(.object(fields))
            })
        }

        private func removeTask(
            _ host: String,
            _ identifier: String,
            expected: Set<String>
        ) async throws {
            let args = [
                "environmentId": JSONValue.string(host),
                "scheduledTaskId": .string(identifier),
            ]
            let result = try await client.call("list_scheduled_tasks", args)
            let items = try result.items("tasks")
            if let task = items.first(where: { $0["scheduledTaskId"] == .string(identifier) }) {
                let keys = [
                    "prompt",
                    "schedule",
                    "projectId",
                    "boundThreadId",
                    "enabled",
                    "sendMode",
                ]
                var stable: [String: JSONValue] = [:]
                for key in keys {
                    stable[key] = task[key]
                }
                guard try expected.contains(Self.fingerprint(.object(stable)))
                else { throw T3Error.foreignEntry }
                _ = try await client.call("delete_scheduled_task", args)
            }
            record.hosts[host]?.tasks[identifier] = nil
            try save()
        }

        func uninstall() async throws {
            pending = []
            _ = try await Self.revoke(owner: owner, file: file)
            record = try T3Record.load(file)
            for host in Set(record.hosts.keys).union((record.projects.owned ?? [:]).keys) {
                let prior = record.hosts[host]
                for project in (prior?.entries.keys.sorted() ?? []).reversed() {
                    do {
                        try await change(host, project, server: .null)
                    } catch { pending.insert(host) }
                }
                for (identifier, expected) in prior?.tasks ?? [:] {
                    do {
                        try await removeTask(host, identifier, expected: expected)
                    } catch { pending.insert(host) }
                }
                var projects = record.projects
                do {
                    try await projects.retire(host, owner: owner)
                } catch { pending.insert(host) }
                record.projects = projects
                if !pending.contains(host) {
                    record.hosts[host] = nil
                }
                try save()
            }
        }
    }
#endif
