import Foundation
import Network

public struct ServerCandidate: Identifiable, Sendable {
    public var id: ServerAccount {
        account
    }

    public let account: ServerAccount
    public let pinConflict: Bool
    let enrollment: SyncedEnrollment?
}

public enum ServerDiscovery {
    private struct Profile: Decodable {
        let accountId: AccountId
        let publicKeyEd25519: String
        let publicUrl: URL
    }

    private static func profiles() -> [ServerAccount] {
        #if os(macOS)
            let folder = URL.homeDirectory.appending(path: ".meatbox/accounts")
            let children = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil
            )
            return (children ?? []).compactMap { directory in
                guard let data = try? Data(contentsOf: directory.appending(path: "profile.json")),
                      let profile = try? JSONDecoder().decode(Profile.self, from: data)
                else { return nil }
                return ServerAccount(id: profile.accountId, name: "", endpoint: profile.publicUrl,
                                     key: profile.publicKeyEd25519)
            }
        #else
            return []
        #endif
    }

    public static func initial(saved: [ServerAccount]) async throws -> [ServerCandidate] {
        let browser = browser()
        browser.start(queue: .global())
        defer { browser.cancel() }
        let initial = try await discover(saved: saved)
        let endpoints = addresses(browser.browseResults)
        guard !endpoints.isEmpty else { return initial }
        return try await discover(saved: saved, additionalEndpoints: endpoints)
    }

    public static func discover(
        saved: [ServerAccount], additionalEndpoints: [URL] = []
    ) async throws -> [ServerCandidate] {
        let records = try SyncedEnrollmentStore.records()
        let pins = saved + records.map(\.account) + profiles()
        var endpoints = Set(pins.map(\.endpoint) + additionalEndpoints)
        if let local = URL(string: MeatboxRuntime.defaultEndpoint) {
            endpoints.insert(local)
        }
        let found = await withTaskGroup(of: ServerAccount?.self) { group in
            for url in endpoints {
                group.addTask {
                    guard let client = try? HTTPInboxTransport(endpoint: url) else { return nil }
                    let account = try? await client.verifyIdentity()
                    await client.stop()
                    return account
                }
            }
            var accounts: [ServerAccount] = []
            for await account in group {
                if let account {
                    accounts.append(account)
                }
            }
            return accounts
        }
        try Task.checkCancellation()
        return candidates(found, pins: pins, records: records)
    }

    static func candidates(
        _ found: [ServerAccount], pins: [ServerAccount], records: [SyncedEnrollment] = []
    ) -> [ServerCandidate] {
        var seen: [AccountId: Set<String>] = [:]
        return found.sorted { $0.endpoint.absoluteString < $1.endpoint.absoluteString }
            .compactMap { account in
                guard seen[account.id, default: []].insert(account.key).inserted,
                      !SyncedEnrollmentStore.dismissed(account.id) else { return nil }
                let conflict = (pins + found).contains {
                    $0.id == account.id && $0.key != account.key
                }
                let record = records.first {
                    $0.account.id == account.id && $0.account.key == account.key &&
                        $0.account.endpoint == account.endpoint
                }
                return ServerCandidate(account: account, pinConflict: conflict, enrollment: record)
            }
    }

    private static func browser() -> NWBrowser {
        NWBrowser(for: .bonjourWithTXTRecord(type: "_meatbox._tcp", domain: nil), using: .tcp)
    }

    private static func addresses(_ results: Set<NWBrowser.Result>) -> [URL] {
        results.compactMap { result in
            guard case let .bonjour(record) = result.metadata,
                  let address = record.dictionary["url"],
                  let url = URL(string: address), url.scheme == "https"
            else { return nil }
            return url
        }
    }

    public static func bonjour() -> AsyncStream<[URL]> {
        let browser = browser()
        return AsyncStream { stream in
            browser.browseResultsChangedHandler = { results, _ in
                stream.yield(addresses(results))
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state {
                    stream.finish()
                }
            }
            stream.onTermination = { _ in browser.cancel() }
            browser.start(queue: .global())
        }
    }
}

public extension ServerAccount {
    func matches(_ candidates: [ServerCandidate]) -> Bool {
        !candidates.contains {
            $0.account.id == id && ($0.pinConflict || $0.account.key != key)
        }
    }
}
