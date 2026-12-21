#if os(macOS)
    import CryptoKit
    import Foundation

    public enum InstallationOutcome: String, CaseIterable, Sendable {
        case configured = "Configured"
        case offline = "Offline"
        case restricted = "Restricted"
        case awaitingAuthorization = "Awaiting authorization"
        case conflict = "Blocked by an existing “meatbox” entry"
        case failed = "Failed"

        init(failure: Error) throws {
            switch failure {
            case T3Error.reconnect: throw failure
            case T3Error.expiredLink: self = .awaitingAuthorization
            case T3Error.restrictedLink, T3Error.remoteLoopback, T3Error.denied: self = .restricted
            case T3Error.unreachable, is URLError: self = .offline
            case T3Error.foreignEntry: self = .conflict
            default: self = .failed
            }
        }
    }

    public struct ProjectSelection: Sendable {
        public struct Project: Identifiable, Sendable {
            public let id: String
            public let name: String
            public let pinned: Bool

            public let mark: ProjectMark

            static func identity(_ item: JSONValue, host: String, instance: String) -> String {
                if let key = item["repositoryIdentity"]?["canonicalKey"]?.string, !key.isEmpty {
                    return "repo:" + key
                }
                return instanceKey(host: host, instance: instance)
            }

            static func instanceKey(host: String, instance: String) -> String {
                "\(host.utf8.count):\(host)\(instance)"
            }
        }

        public enum Scope: Sendable { case all, selected }
        public private(set) var projects: [Project] = []
        public private(set) var archived: [String] = []
        private(set) var knownIDs: Set<String> = []
        private(set) var rule: T3Selection = .all(excluding: [])
        private var installed = false

        public init() {}

        public init(
            inventory: [String: [String: JSONValue]], local: String, home: URL,
            rule: T3Selection = .all(excluding: []), knownIDs: Set<String> = [],
            installed: Bool = false
        ) throws {
            self.installed = installed
            var unique: [String: Project] = [:]
            var aliases: [String: Set<String>] = [:]
            for host in inventory.keys.sorted() {
                for (instance, item) in (inventory[host] ?? [:]).sorted(by: { $0.key < $1.key }) {
                    let path = try item.required("workspaceRoot")
                    guard !T3ProjectSync.scratch(path, home: host == local ? home : nil)
                    else { continue }
                    let name = try item.required("title")
                    if (item["archivedAt"] ?? .null) != .null {
                        archived.append(name)
                        continue
                    }
                    let id = Project.identity(item, host: host, instance: instance)
                    let key = Project.instanceKey(host: host, instance: instance)
                    if key != id {
                        aliases[id, default: []].insert(key)
                    }
                    let pinned = item["pinnedAt"]?.string != nil || item["pinned"] == .bool(true)
                    if unique[id] == nil || pinned && unique[id]?.pinned == false {
                        let digest = SHA256.hash(data: Data(id.utf8)).hex
                        let mark = try ProjectMark(id: ProjectId(digest), name: name)
                        unique[id] = Project(id: id, name: name, pinned: pinned, mark: mark)
                    }
                }
            }
            self.rule = rule.merging(aliases)
            self.knownIDs = knownIDs.subtracting(aliases.values.joined()).union(unique.keys)
                .union(self.rule.ids)
            projects = unique.values.sorted {
                if $0.pinned != $1.pinned {
                    return $0.pinned
                }
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }

        public func visible(query: String, pinned: Bool) -> [Project] {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return projects.filter {
                (!pinned || $0.pinned) && (text.isEmpty || $0.name.localizedStandardContains(text))
            }
        }

        public func checked(_ project: Project) -> Bool {
            rule.includes(project.id)
        }

        public mutating func toggle(_ project: Project) {
            switch rule {
            case var .all(excluded):
                excluded.formSymmetricDifference([project.id])
                rule = .all(excluding: excluded)
            case var .selected(selected):
                selected.formSymmetricDifference([project.id])
                rule = .selected(selected)
            }
        }

        public var scope: Scope {
            get {
                if case .all = rule {
                    return .all
                }
                return .selected
            }
            set {
                guard scope != newValue else { return }
                switch rule {
                case let .all(excluded): rule = .selected(knownIDs.subtracting(excluded))
                case let .selected(selected): rule = .all(excluding: knownIDs.subtracting(selected))
                }
            }
        }

        public mutating func selectAll() {
            let available = Set(projects.map(\.id))
            switch rule {
            case let .all(excluded): rule = .all(excluding: excluded.subtracting(available))
            case let .selected(selected): rule = .selected(selected.union(available))
            }
        }

        public mutating func pinnedOnly() {
            rule = .selected(unavailableSelection.union(projects.filter(\.pinned).map(\.id)))
        }

        public mutating func clear() {
            rule = .selected(unavailableSelection)
        }

        private var unavailableSelection: Set<String> {
            knownIDs.subtracting(projects.map(\.id)).filter(rule.includes)
        }

        public var count: Int {
            projects.filter(checked).count
        }

        public var canInstall: Bool {
            switch rule {
            case .all: true
            case let .selected(ids): installed || !ids.isEmpty
            }
        }

        public var summary: String {
            let (main, detail) = summaryLabels
            return "\(main) · \(detail)"
        }

        public var summaryLabels: (main: String, detail: String) {
            let total = projects.count
            let count = count
            let label = count == 1 ? "project" : "projects"
            if scope == .selected {
                return ("\(count) \(label)", "Selected only")
            }
            if count == total {
                return ("All \(count) \(label)", "Future projects included")
            }
            return ("\(count) of \(total) projects", "\(total - count) excluded")
        }
    }

    extension T3Selection {
        var ids: Set<String> {
            switch self {
            case let .all(ids), let .selected(ids): ids
            }
        }

        func merging(_ aliases: [String: Set<String>]) -> Self {
            var ids = ids
            for (id, stale) in aliases {
                if !ids.isDisjoint(with: stale) {
                    ids.insert(id)
                }
                ids.subtract(stale)
            }
            return switch self {
            case .all: .all(excluding: ids)
            case .selected: .selected(ids)
            }
        }

        func instances(_ items: [String: JSONValue], host: String) -> Self {
            let allowed = Set(items.compactMap { instance, item in
                let keys = [
                    ProjectSelection.Project.identity(item, host: host, instance: instance),
                    ProjectSelection.Project.instanceKey(host: host, instance: instance),
                ]
                let included = if case .all = self {
                    keys.allSatisfy(includes)
                } else {
                    keys.contains(where: includes)
                }
                return included ? instance : nil
            })
            switch self {
            case .all: return .all(excluding: Set(items.keys).subtracting(allowed))
            case .selected: return .selected(allowed)
            }
        }
    }
#endif
