#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Testing

    extension CLIRelease {
        static func synthetic(
            _ version: String, digest: String = String(repeating: "a", count: 64)
        ) -> Self {
            Self(version: version, archives: Dictionary(uniqueKeysWithValues: platforms.map {
                ($0, digest)
            }))!
        }
    }

    @Test(arguments: [
        (HostUpdateRecord(), false, false, false),
        (HostUpdateRecord(), true, false, true),
        (HostUpdateRecord(), false, true, true),
        (HostUpdateRecord(checkedRelease: "0.3.0"), true, true, false),
        (HostUpdateRecord(checkedRelease: "0.2.0"), false, false, true),
        (HostUpdateRecord(checkedRelease: "0.2.0", absent: true), false, false, false),
        (HostUpdateRecord(checkedRelease: "0.2.0", absent: true), true, false, true),
        (HostUpdateRecord(checkedRelease: "0.2.0", absent: true), false, true, true),
        (HostUpdateRecord(lastFailureAt: Date(timeIntervalSince1970: 1)), true, true, false),
        (HostUpdateRecord(checkedRelease: "0.2.0", lastFailureAt: Date(timeIntervalSince1970: 1)),
         true, false, false),
        (HostUpdateRecord(lastFailureAt: Date(timeIntervalSince1970: -86400)), true, false, true),
    ])
    func hostUpdateIsDue(
        record: HostUpdateRecord, enrolled: Bool, probe: Bool, expected: Bool
    ) {
        #expect(record.isDue(appRelease: "0.3.0", enrolledPublisher: enrolled,
                             probeForServer: probe, now: Date(timeIntervalSince1970: 2))
                == expected)
    }

    extension LinkedHostSetupTests {
        private func reply(_ outcome: String, _ release: String, _ account: AccountId) {
            peer.withLock {
                $0.outputs[host] = .object([
                    "outcome": .string(outcome), "release": .string(release),
                    "accountId": .string(account.stringValue),
                ])
            }
        }

        private func forgetUpdates(_ hosts: [String], _ account: AccountId) {
            RemoteServerHosts[account] = nil
            for host in hosts {
                UserDefaults.standard.removeObject(forKey: "hostUpdate.\(host)")
            }
        }

        @Test func hostUpdateRecordsTheAppReleaseAndTheServerHost() async throws {
            defer { withExtendedLifetime(server) {} }
            let release = CLIRelease.synthetic("0.3.0")
            let account = try AccountId("acct_\(host)")
            defer { forgetUpdates([host], account) }
            for (outcome, reported) in [("updated", "0.3.0"), ("newer", "0.4.0")] {
                forgetUpdates([host], account)
                reply(outcome, reported, account)
                try await LinkedHostSetup.update(host, to: release, account: account,
                                                 client: client(url))
                #expect(HostUpdateRecord.saved(for: host)
                    == HostUpdateRecord(checkedRelease: "0.3.0"))
                #expect(RemoteServerHosts[account] == host)
            }
            #expect(peer.withLock { $0.organized.count } == 2)
            let launch = try #require(peer.withLock { $0.launches.first })
            #expect(try launch.required("message").contains(release.updateCommand()))
            #expect(launch["outputSchema"]?["required"]
                == .array([.string("outcome"), .string("release")]))
            #expect(UserDefaults.standard.data(forKey: "setup.update.0.3.0.\(host)") == nil)
        }

        @Test func failedHostWaitsThenRetriesWithoutBlockingAnother() async throws {
            defer { withExtendedLifetime(server) {} }
            let release = CLIRelease.synthetic("0.3.0")
            let account = try AccountId("acct_\(host)")
            defer { forgetUpdates([host, "probe"], account) }
            func due(after hours: Double, on host: String) -> Bool {
                HostUpdateRecord.saved(for: host)
                    .isDue(appRelease: "0.3.0", enrolledPublisher: true, probeForServer: false,
                           now: .now + hours * 3600)
            }
            reply("current", "0.3.0", account)
            async let refused: Void = LinkedHostSetup.update("probe", to: release, account: account,
                                                             client: client(url))
            async let sibling: Void = LinkedHostSetup.update(host, to: release, account: account,
                                                             client: client(url))
            _ = try await (refused, sibling)
            #expect(HostUpdateRecord.saved(for: host) == HostUpdateRecord(checkedRelease: "0.3.0"))
            #expect(!due(after: 23, on: "probe"))
            #expect(due(after: 25, on: "probe"))

            forgetUpdates([host], account)
            reply("updated", "0.2.0", account)
            try await LinkedHostSetup.update(host, to: release, account: account,
                                             client: client(url))
            #expect(!due(after: 0, on: host))
            #expect(due(after: 25, on: host))
            #expect(RemoteServerHosts[account] == nil)
            reply("updated", "0.3.0", account)
            try await LinkedHostSetup.update(host, to: release, account: account,
                                             client: client(url))
            #expect(HostUpdateRecord.saved(for: host) == HostUpdateRecord(checkedRelease: "0.3.0"))
            let requests = peer.withLock { $0.launches.map { $0["clientRequestId"] } }
            #expect(Set(requests).count == 3)
        }
    }
#endif
