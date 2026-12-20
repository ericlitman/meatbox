#if os(macOS)
    import CryptoKit
    import Foundation

    @MainActor public final class T3Integration {
        public private(set) var publishers: [String: Publisher] = [:]
        public private(set) var outcomes: [String: InstallationOutcome] = [:]
        let owner: HTTPInboxTransport
        let client: T3MCPClient
        let file: URL
        private var record: T3Record
        private var publisherScopes: [String: PublisherScope] = [:]
        public var names: [String: String] {
            (record.labels ?? [:]).merging([client.server.environmentId: "This Mac"]) { $1 }
        }

        public var projectRule: T3Selection {
            record.projectRule ?? .all(excluding: [])
        }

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

        public func inventory(keeping edits: ProjectSelection?) async throws -> ProjectSelection {
            let server = client.server
            let items = try await Self.scanProjects(client)
            let rule = edits?.rule ?? projectRule
            let known = (record.projects.knownIDs ?? []).union(edits?.knownIDs ?? [])
            return try ProjectSelection(inventory: items, local: server.environmentId,
                                        home: server.home, rule: rule, knownIDs: known,
                                        installed: registered)
        }

        public func sync(_ selection: ProjectSelection) async throws {
            try await sync([:], setup: selection)
        }

        public func sync(_ selections: [String: T3Selection] = [:]) async throws {
            try await sync(selections, setup: nil)
        }

        private func sync(
            _ selections: [String: T3Selection], setup: ProjectSelection?
        ) async throws {
            let capabilities = try await client.call("orchestrator_capabilities")
            guard capabilities["runtimeMode"] == .string("full-access")
            else { throw T3Error.denied }
            let hosts = try await Self.allHosts(client)
            let endpoint = try await owner.sessionInfo().publicUrl
            pending = Set(record.hosts.keys).subtracting(hosts.keys)
            outcomes = Dictionary(uniqueKeysWithValues: pending.map { ($0, .offline) })
            publisherScopes.removeAll()
            publishers = outcomes.mapValues { .unavailable($0) }
            let offline = names.filter { pending.contains($0.key) }
            record.labels = hosts.mapValues { $0["label"]?.string ?? "" }
                .merging(offline) { current, _ in current }
            if let setup {
                record.projectRule = setup.rule
                record.projects.knownIDs = setup.knownIDs.union(record.projects.knownIDs ?? [])
            } else if !selections.isEmpty {
                record.projectRule = nil
                record.projects.knownIDs = nil
            }
            try Task.checkCancellation()
            try save()
            for host in hosts.keys.sorted() {
                try Task.checkCancellation()
                let selection = selections[host] ?? record.selections[host] ?? .all(excluding: [])
                try await syncHost(host, info: hosts[host], endpoint: endpoint,
                                   selection: selection, localCapabilities: capabilities)
            }
        }
    }

    extension T3Integration {
        private func syncHost(
            _ host: String, info: JSONValue?, endpoint: URL, selection: T3Selection,
            localCapabilities: JSONValue
        ) async throws {
            let local = host == client.server.environmentId
            if !local {
                do {
                    try await checkRemote(host, info: info, endpoint: endpoint)
                } catch {
                    try Task.checkCancellation()
                    let failure = try InstallationOutcome(failure: error)
                    pending.insert(host)
                    outcomes[host] = failure
                    publishers[host] = .unavailable(failure)
                    return
                }
            }
            do {
                if try await reconcile(host, endpoint: endpoint, selection: selection) {
                    outcomes[host] = .configured
                }
            } catch {
                try Task.checkCancellation()
                pending.insert(host)
                outcomes[host] = try InstallationOutcome(failure: error)
            }
            guard endpoint.scheme == "https", let scope = publisherScopes[host] else { return }
            do {
                let result = local ? localCapabilities : try await client.call(
                    "orchestrator_capabilities", ["environmentId": .string(host)]
                )
                let providers = try HostProviders(result)
                if providers.needsPublisher {
                    publishers[host] = providers.runner
                        .map { .ready($0, scope) } ?? .unavailable(.restricted)
                }
            } catch {
                try Task.checkCancellation()
                let failure = (try? InstallationOutcome(failure: error)) ?? .awaitingAuthorization
                publishers[host] = .unavailable(failure)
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
                    items, environment: host, home: home, selection: selection, owner: owner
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

        func reconcile(_ host: String, endpoint: URL, selection: T3Selection) async throws -> Bool {
            let items = try await T3ProjectSync.scan(client, environment: host)
            let selection = record.projectRule?.instances(items, host: host) ?? selection
            record.selections[host] = selection
            let mapped = try await syncProjects(items, host: host, selection: selection)
            let all = selection.isUnrestricted && projectRule.isUnrestricted
            if all || !mapped.isEmpty {
                publisherScopes[host] = PublisherScope(allowAllProjects: all,
                                                       projectIds: all ? [] : Set(mapped.values))
            }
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
            case .all:
                try await change(host, "", server: server(url, header, enabled: true))
                return true
            case .selected:
                try await change(host, "", server: .null)
                return !keep.isEmpty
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
            record.registered
        }

        var needsCleanup: Bool {
            record.hosts.values.contains(where: \.revoked)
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
                    record.selections[host] = nil
                }
                try save()
            }
            if pending.isEmpty {
                record.selections = [:]
                record.projectRule = nil
                record.labels = nil
                record.projects.knownIDs = nil
                record.projects.owned = nil
                try save()
            }
        }
    }
#endif
