#if os(macOS)
    import CryptoKit
    import Foundation

    public enum T3Selection: Codable, Sendable {
        case all(excluding: Set<String>)
        case selected(Set<String>)

        var isUnrestricted: Bool {
            switch self {
            case let .all(excluded): excluded.isEmpty
            case .selected: false
            }
        }

        func includes(_ project: String) -> Bool {
            switch self {
            case let .all(excluded): !excluded.contains(project)
            case let .selected(selected): selected.contains(project)
            }
        }
    }

    struct T3ProjectSync: Codable {
        var knownIDs: Set<String>?
        var repositories: [String: String] = [:]
        var instances: [String: [String: String]] = [:]
        var applied: [String: Set<JSONValue>] = [:]
        var owned: [String: Set<JSONValue>]?

        static func scan(
            _ client: T3MCPClient,
            environment: String
        ) async throws -> [String: JSONValue] {
            var args = ["environmentId": JSONValue.string(environment)]
            var result: [String: JSONValue] = [:]
            var seen = Set<JSONValue>()
            while true {
                let page = try await client.call("t3_project_list", args)
                for item in try page.items("projects") {
                    try result[item.required("id")] = item
                }
                guard let cursor = page["nextCursor"] else { throw T3Error.incompleteScan }
                if cursor == .null {
                    return result.filter { ($0.value["deletedAt"] ?? .null) == .null }
                }
                guard seen.insert(cursor).inserted else { throw T3Error.incompleteScan }
                args["cursor"] = cursor
            }
        }

        static func scratch(_ path: String, home: URL?) -> Bool {
            if let home {
                let scratch = home.appending(path: "scratch").resolvingSymlinksInPath().path
                let root = URL(filePath: path).resolvingSymlinksInPath().path
                return root == scratch || root.hasPrefix(scratch + "/")
            }
            return path.hasSuffix("/.t3/scratch") || path.contains("/.t3/scratch/")
        }

        static func remote(_ value: String) -> String? {
            guard !value.contains(where: \.isWhitespace) else { return nil }
            if !value.contains("://") {
                guard
                    let colon = value.firstIndex(of: ":"), !value[..<colon].contains("/"),
                    !value[value.index(after: colon)...].contains("@") else { return nil }
                return value
            }
            guard
                var parts = URLComponents(string: value), let scheme = parts.scheme,
                ["https", "http", "git", "ssh"].contains(scheme),
                parts.host != nil else { return nil }
            if ["https", "http"].contains(scheme) {
                parts.user = nil
            }
            parts.password = nil
            parts.query = nil
            parts.fragment = nil
            return parts == URLComponents(string: value) ? value : parts.string
        }

        private static func commonDirectory(_ path: String) async -> String? {
            await Task.detached {
                let task = Process()
                task.executableURL = URL(filePath: "/usr/bin/git")
                task.arguments = [
                    "-C",
                    path,
                    "rev-parse",
                    "--path-format=absolute",
                    "--git-common-dir",
                ]
                task.standardError = FileHandle.nullDevice
                let output = Pipe()
                task.standardOutput = output
                do { try task.run() } catch { return nil }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                guard
                    task.terminationStatus == 0,
                    let raw = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .newlines)
                else { return nil }
                return URL(filePath: raw).resolvingSymlinksInPath().path
            }.value
        }

        private static func bindings(
            _ item: JSONValue,
            environment: String,
            local: Bool
        ) async throws -> [JSONValue] {
            func binding(_ kind: String, _ value: String) -> JSONValue {
                .object(["kind": .string(kind), "value": .string(value), "subtreeRelPath": .null,
                         "environmentId": kind == "git_remote" ? .null : .string(environment)])
            }
            var result = try [binding("t3_project", item.required("id"))]
            let value = item["repositoryIdentity"]?["locator"]?["remoteUrl"]?.string
            if let remote = value.flatMap(remote) {
                result.append(binding("git_remote", remote))
            }
            if local {
                let path = try item.required("workspaceRoot")
                if let dir = await commonDirectory(path) {
                    result.append(binding("git_common_dir", dir))
                }
            }
            return result
        }

        private static func create(
            _ identity: String,
            title: String,
            directory: JSONValue,
            owner: HTTPInboxTransport
        ) async throws -> String {
            let slug = "t3-" + SHA256.hash(data: Data(identity.utf8)).hex
            let projects = try directory.items("projects")
            if let match = projects.first(where: { $0["slug"] == .string(slug) }) {
                return try match.required("projectId")
            }
            let created = try await owner.t3("projects", method: "POST", body: .object([
                "displayName": .string(title), "slug": .string(slug),
            ]))
            return try created.required("projectId")
        }

        mutating func sync(
            _ items: [String: JSONValue],
            environment: String,
            home: URL?,
            selection: T3Selection,
            owner: HTTPInboxTransport
        ) async throws -> [String: String] {
            let directory = try await owner.t3("projects")
            let existing = try directory.items("bindings")
            var mapped: [String: String] = [:]
            var desired: [String: Set<JSONValue>] = [:]
            for (instance, item) in items.sorted(by: { $0.key < $1.key }) {
                let path = try item.required("workspaceRoot")
                guard
                    (item["archivedAt"] ?? .null) == .null,
                    !Self.scratch(path, home: home) else { continue }
                knownIDs?.insert(ProjectSelection.Project.identity(
                    item, host: environment, instance: instance
                ))
                guard selection.includes(instance) else { continue }
                let bindings = try await Self.bindings(
                    item, environment: environment, local: home != nil
                )
                let key = item["repositoryIdentity"]?["canonicalKey"]?.string
                let bound = existing.first { $0["kind"] == .string("t3_project") &&
                    $0["environmentId"] == .string(environment) && $0["value"] == .string(instance)
                    && ($0["subtreeRelPath"] ?? .null) == .null
                }
                let manual = bound.flatMap { owned?[environment]?.contains($0) == true ? nil : $0 }
                let previous = (bound?["projectId"]?.string ?? instances[environment]?[instance])
                    .flatMap { key != nil && repositories.values.contains($0) ? nil : $0 }
                let known = manual?["projectId"]?.string ?? key.flatMap { repositories[$0] }
                    ?? previous
                let project: String = if let known {
                    known
                } else {
                    try await Self.create(
                        key ?? (environment + "/" + instance),
                        title: item.required("title"),
                        directory: directory,
                        owner: owner
                    )
                }
                mapped[instance] = project
                if let key, repositories[key] == nil {
                    repositories[key] = project
                }
                desired[project, default: []].formUnion(bindings)
            }
            try await reconcile(desired, existing: Set(existing), environment: environment,
                                owner: owner)
            instances[environment] = mapped
            return mapped
        }

        mutating func retire(_ environment: String, owner: HTTPInboxTransport) async throws {
            let existing = try await owner.t3("projects").items("bindings")
            try await reconcile(
                [:],
                existing: Set(existing),
                environment: environment,
                owner: owner
            )
        }

        private mutating func reconcile(
            _ desired: [String: Set<JSONValue>],
            existing: Set<JSONValue>,
            environment: String,
            owner: HTTPInboxTransport
        ) async throws {
            var existing = existing
            var hosts = owned ?? [:]
            var bindings = hosts.removeValue(forKey: environment) ?? []
            defer {
                hosts[environment] = bindings
                owned = hosts
            }
            let others = Set(hosts.values.joined())
            for binding in bindings.union(others) {
                let project = try binding.required("projectId")
                let source = Self.source(binding)
                let wanted = desired[project]?.contains(source) == true
                if wanted, existing.contains(binding) {
                    bindings.insert(binding)
                    continue
                }
                if !others.contains(binding), !wanted {
                    if existing.contains(binding) {
                        let identifier = try binding.required("bindingId")
                        _ = try await owner.t3(
                            "projects/" + project + "/bindings/" + identifier, method: "DELETE"
                        )
                        existing.remove(binding)
                    }
                    applied[project]?.remove(source)
                }
                bindings.remove(binding)
            }
            for (project, sources) in desired {
                for source in sources where applied[project]?.contains(source) != true {
                    if source["kind"] == .string("git_common_dir"), existing.contains(where: {
                        $0["projectId"] != .string(project) && $0["kind"] == source["kind"]
                            && $0["value"] == source["value"]
                            && ($0["subtreeRelPath"] ?? .null) == .null
                            && [JSONValue.null, source["environmentId"] ?? .null]
                            .contains($0["environmentId"] ?? .null)
                    }) {
                        continue
                    }
                    if !existing.contains(where: {
                        $0["projectId"] == .string(project) && Self.source($0) == source
                    }) {
                        let created = try await owner.t3(
                            "projects/" + project + "/bindings", method: "POST", body: source
                        )
                        bindings.insert(created)
                    }
                    applied[project, default: []].insert(source)
                }
            }
        }

        private static func source(_ binding: JSONValue) -> JSONValue {
            .object(["kind": binding["kind"] ?? .null, "value": binding["value"] ?? .null,
                     "environmentId": binding["environmentId"] ?? .null,
                     "subtreeRelPath": binding["subtreeRelPath"] ?? .null])
        }
    }
#endif
