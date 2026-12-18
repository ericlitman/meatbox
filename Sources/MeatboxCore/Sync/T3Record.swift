#if os(macOS)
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

        var registered: Bool {
            !hosts.isEmpty || !selections.isEmpty || projectRule != nil
                || !(projects.owned ?? [:]).isEmpty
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
#endif
