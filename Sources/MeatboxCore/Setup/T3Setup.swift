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
            cleanup: [String], rule: T3Selection,
            serverHost: String, serverStatus: ServerT3?, serverCommand: String?,
            updates: [String: HostUpdateFailure], localUpdateBlocked: Bool
        ) {
            let hosts = Set(names.keys).union(outcomes.keys).union(publishers.keys).union(cleanup)
            let count = hosts.count == 1 ? "1 host" : "\(hosts.count) hosts"
            let scope = "\(count) · \(rule.label)"
            summary = serverStatus == .connected ? "Connected · \(scope)" : scope
            let server: Host? = switch serverStatus {
            case .notConnected: Host(id: serverHost, name: serverHost,
                                     problem: "T3 Code not connected", command: serverCommand)
            case .reconnect: Host(id: serverHost, name: serverHost,
                                  problem: "Reconnect T3 Code", command: serverCommand)
            case .offline: Host(id: serverHost, name: serverHost,
                                problem: "T3 Code offline", command: nil)
            case .connected, nil: nil
            }
            let blocked = "Update blocked by another Meatbox server"
            let local = localUpdateBlocked
                ? Host(id: "This Mac", name: "This Mac", problem: blocked, command: nil) : nil
            let updateProblems = updates.mapValues { $0.programInUse ? blocked : "Update failed" }
            let rows = hosts.union(updates.keys).sorted()
            attention = [server, local].compactMap(\.self) + rows.compactMap { host in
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
                problems += [updateProblems[host]].compactMap(\.self)
                guard !problems.isEmpty else { return nil }
                let name = names[host]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return Host(id: host, name: name.isEmpty ? host : name,
                            problem: problems.joined(separator: " · "), command: commands[host])
            }
        }
    }
#endif
