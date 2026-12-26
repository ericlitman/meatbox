#if os(macOS)
    import Foundation

    public struct HostUpdateRecord: Codable, Sendable, Equatable {
        var checkedRelease: String?
        var absent = false

        private static func key(_ host: String) -> String {
            "hostUpdate.\(host)"
        }

        public static func saved(for host: String) -> Self {
            UserDefaults.standard.data(forKey: key(host))
                .flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
        }

        func save(for host: String) {
            try? UserDefaults.standard.set(JSONEncoder().encode(self), forKey: Self.key(host))
        }

        public func isDue(
            appRelease: String, enrolledPublisher: Bool, probeForServer: Bool,
            failure: HostUpdateFailure?, now: Date
        ) -> Bool {
            if let failure {
                return failure.retryAt <= now
            }
            if checkedRelease == appRelease {
                return false
            }
            return enrolledPublisher || probeForServer || checkedRelease != nil && !absent
        }
    }

    public struct HostUpdateFailure: Sendable, Equatable {
        public let programInUse: Bool
        public let retryAt: Date
        let wait: TimeInterval

        public init(_ error: any Error, after previous: Self?, now: Date) {
            programInUse = error as? T3Error == .programInUse
            wait = previous.map { $0.wait * 2 } ?? 3600
            retryAt = now.addingTimeInterval(wait)
        }
    }

    public enum RemoteServerHosts {
        private static let key = "remoteServerHosts"

        public static subscript(account: AccountId) -> String? {
            get {
                UserDefaults.standard.dictionary(forKey: key)?[account.stringValue] as? String
            }
            set {
                var hosts = UserDefaults.standard.dictionary(forKey: key) ?? [:]
                hosts[account.stringValue] = newValue
                UserDefaults.standard.set(hosts, forKey: key)
            }
        }
    }

    struct HostUpdateResult: Decodable {
        enum Outcome: String, Decodable {
            case updated, current, newer, unmanaged, absent
        }

        let outcome: Outcome
        let release: String
        let accountId: String?
    }

    extension LinkedHostSetup {
        func update(
            to release: CLIRelease, runner: HostProviders.Runner
        ) async throws -> HostUpdateResult {
            let schema = Self.schema(
                ["outcome": "string", "release": "string", "accountId": "string"],
                optional: ["accountId"]
            )
            do {
                let receipt = try await launch(release.updateCommand(), output: schema,
                                               runner: runner)
                let result = try await wait(receipt) { output in
                    let result = try JSONDecoder().decode(HostUpdateResult.self,
                                                          from: JSONEncoder().encode(output))
                    let installed = [.updated, .current].contains(result.outcome)
                    guard !installed || result.release == release.version
                    else { throw T3Error.mismatch }
                    return result
                }
                try await archive(receipt)
                return result
            } catch {
                if !Task.isCancelled {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                throw error
            }
        }

        public static func update(
            _ host: String, to release: CLIRelease, account: AccountId, client: T3MCPClient
        ) async throws {
            let modes = try await client.call("orchestrator_capabilities",
                                              ["environmentId": .string(host)])
            guard let runner = try HostProviders(modes).runner else { throw T3Error.absent }
            let setup = LinkedHostSetup(host: host, purpose: "update.\(release.version)",
                                        client: client)
            let result = try await setup.update(to: release, runner: runner)
            if result.accountId == account.stringValue {
                RemoteServerHosts[account] = host
            }
            guard result.outcome != .unmanaged else { throw T3Error.programInUse }
            HostUpdateRecord(checkedRelease: release.version,
                             absent: result.outcome == .absent).save(for: host)
        }
    }
#endif
