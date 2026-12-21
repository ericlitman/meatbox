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

    struct T3Record: Codable {
        var hosts: [String: T3Host] = [:]
        var projects = T3ProjectSync()
        var selections: [String: T3Selection] = [:]
        var projectRule: T3Selection?
        var labels: [String: String]?

        var registered: Bool {
            !hosts.isEmpty || !selections.isEmpty || projectRule != nil
                || !(projects.owned ?? [:]).isEmpty
        }

        func publisherProjects(_ host: String, available: Set<String>) -> Set<String> {
            guard hosts[host]?.revoked != true, let selection = selections[host] else { return [] }
            if selection.isUnrestricted, (projectRule ?? .all(excluding: [])).isUnrestricted {
                return available
            }
            let mapped = (projects.instances[host] ?? [:]).compactMap { instance, project in
                selection.includes(instance) ? project : nil
            }
            return available.intersection(mapped)
        }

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

        static func registered(in file: URL) throws -> Bool {
            try T3Record.load(file).registered
        }

        static func installed(in folder: URL) throws -> Bool {
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
                .contains { try T3Record.load($0).registered }
        }

        nonisolated static func pairingHost(
            _ environment: String,
            available: Set<String>,
            file: URL
        ) -> PairingHost {
            guard let record = try? T3Record.load(file) else { return PairingHost() }
            return PairingHost(
                label: record.labels?[environment],
                selected: record.publisherProjects(environment, available: available)
            )
        }
    }

    extension T3Integration {
        static func fingerprint(_ value: JSONValue) throws -> String {
            try SHA256.hash(data: Data(value.canonicalJSON().utf8)).hex
        }

        static func ours(_ value: JSONValue, _ url: String) -> Bool {
            value["url"] == .string(url) && value["command"] == nil
        }

        static func adoptable(
            _ current: JSONValue, as server: JSONValue, url: String?
        ) -> Bool {
            if current == .null || current == server && server["headers"] == nil {
                return true
            }
            guard let url, ours(current, url) else { return false }
            return server == .null || server["headers"]?["Authorization"]?.string != nil
        }
    }
#endif
