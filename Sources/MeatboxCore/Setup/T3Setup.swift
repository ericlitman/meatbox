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
        public enum Action: Sendable, Equatable {
            case openT3Code
            case copyCommand(String)
        }

        public struct Host: Identifiable, Sendable, Equatable {
            public let id: String
            public let name: String
            public let status: String
            public let action: Action?
        }

        public let summary: String
        public let hosts: [Host]

        public init(
            names: [String: String], outcomes: [String: InstallationOutcome],
            publishers: [String: PublisherStatus], cleanup: [String], rule: T3Selection,
            serverHost: String, serverStatus: ServerT3?, serverCommand: String?,
            updates: [String: HostUpdateFailure], localUpdateBlocked: Bool
        ) {
            let known = Set(names.keys).union(outcomes.keys).union(publishers.keys).union(cleanup)
            let count = known.count == 1 ? "1 host" : "\(known.count) hosts"
            let scope = "\(count) · \(rule.label)"
            summary = serverStatus == .connected ? "Connected · \(scope)" : scope
            let setup = serverCommand.map(Action.copyCommand)
            let server: Host? = switch serverStatus {
            case .notConnected: Host(id: serverHost, name: serverHost,
                                     status: "T3 Code not connected", action: setup)
            case .reconnect: Host(id: serverHost, name: serverHost,
                                  status: "Reconnect T3 Code", action: setup)
            case .offline: Host(id: serverHost, name: serverHost,
                                status: "T3 Code offline", action: nil)
            case .connected, nil: nil
            }
            let blocked = "Update blocked by another Meatbox server"
            let local = localUpdateBlocked
                ? Host(id: "This Mac", name: "This Mac", status: blocked, action: nil) : nil
            let updateStatus = updates.mapValues { $0.programInUse ? blocked : "Update failed" }
            let rows = known.union(updates.keys).sorted()
            hosts = [server, local].compactMap(\.self) + rows.compactMap { host in
                let outcome = outcomes[host]
                let publisher = publishers[host]
                let parts = [
                    outcome == .configured ? nil : outcome?.rawValue,
                    publisher?.label,
                    cleanup.contains(host) ? "Cleanup pending" : nil,
                    updateStatus[host],
                ].compactMap(\.self)
                guard !parts.isEmpty else { return nil }
                let action: Action? = switch (outcome, publisher) {
                case (.restricted, _), (.awaitingAuthorization, _): .openT3Code
                case let (_, .incomplete(command)): .copyCommand(command)
                default: nil
                }
                let name = names[host]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return Host(id: host, name: name.isEmpty ? host : name,
                            status: parts.joined(separator: " · "), action: action)
            }
        }
    }

    private extension PublisherStatus {
        var label: String? {
            switch self {
            case .enrolled: nil
            case .running: "Setting up…"
            case .incomplete: "Publisher setup incomplete"
            }
        }
    }
#endif
