#if os(macOS)
    import Foundation

    public enum T3SetupIntent: Sendable {
        case connect, editProjects, chooseServerHost

        public enum Destination: Sendable {
            case installAll, installSaved, picker, hosts
        }

        public func destination(registered: Bool) -> Destination {
            switch self {
            case .connect: registered ? .installSaved : .installAll
            case .editProjects: .picker
            case .chooseServerHost: .hosts
            }
        }
    }

    public extension T3Selection {
        var label: String {
            switch self {
            case let .all(ids):
                ids.isEmpty ? "All projects" : "All projects except \(ids.count)"
            case let .selected(ids):
                ids.count == 1 ? "1 project" : "\(ids.count) projects"
            }
        }
    }

    public struct T3Health: Sendable {
        public struct Host: Identifiable, Sendable, Equatable {
            public let id: String
            public let name: String
            public let problem: String
            public let command: String?
        }

        public let summary: String
        public let attention: [Host]

        public init(
            names: [String: String], outcomes: [String: InstallationOutcome],
            publishers: [String: PublisherStatus], commands: [String: String],
            cleanup: [String], rule: T3Selection
        ) {
            let hosts = Set(names.keys).union(outcomes.keys).union(publishers.keys).union(cleanup)
            let count = hosts.count == 1 ? "1 host" : "\(hosts.count) hosts"
            summary = "Connected · \(count) · \(rule.label)"
            attention = hosts.sorted().compactMap { host in
                var problems: [String] = []
                if let outcome = outcomes[host], outcome != .configured {
                    problems.append("Registration \(outcome.rawValue.lowercased())")
                }
                switch publishers[host] {
                case let .unavailable(reason):
                    problems.append("Publisher setup \(reason.rawValue.lowercased())")
                case .incomplete: problems.append("Publisher setup incomplete")
                case .enrolled, .running, nil: break
                }
                if cleanup.contains(host) {
                    problems.append("Cleanup pending")
                }
                guard !problems.isEmpty else { return nil }
                let name = names[host]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return Host(id: host, name: name.isEmpty ? host : name,
                            problem: problems.joined(separator: " · "), command: commands[host])
            }
        }
    }
#endif
