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

    static func pinned(_ record: SyncedEnrollment) async -> ServerAccount? {
        let account = record.account
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let directory = AccountDirectory(root: root, accountId: account.id)
        defer {
            try? directory.invalidate {}
            try? FileManager.default.removeItem(at: root)
        }
        let memory = InMemoryCredentialStore()
        memory.setToken(record.token, for: account.id)
        guard let client = try? HTTPInboxTransport(
            endpoint: account.endpoint, account: directory, publicKeyEd25519: account.key,
            credentials: memory, migrationSeq: record.migrationSeq
        ) else { return nil }
        let verified = try? await client.verifyIdentity()
        await client.stop()
        return verified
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
        let hint = try? await URL(string: MeatboxRuntime.fetchHealth().endpoint)
        if let hint, let advertised = try? EndpointMigration.normalized(hint) {
            endpoints.insert(advertised)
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
            for record in records {
                group.addTask { await pinned(record) }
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

    static func conflicts(_ account: ServerAccount, pins: [ServerAccount]) -> Bool {
        pins.contains { $0.id == account.id && $0.key != account.key }
    }

    public static func matchesPins(
        _ account: ServerAccount, saved: [ServerAccount]
    ) throws -> Bool {
        let pins = try saved + SyncedEnrollmentStore.records().map(\.account) + profiles()
        return !conflicts(account, pins: pins)
    }

    static func candidates(
        _ found: [ServerAccount], pins: [ServerAccount], records: [SyncedEnrollment] = []
    ) -> [ServerCandidate] {
        var seen: [AccountId: Set<String>] = [:]
        return found.sorted { $0.endpoint.absoluteString < $1.endpoint.absoluteString }
            .compactMap { account in
                guard seen[account.id, default: []].insert(account.key).inserted,
                      !SyncedEnrollmentStore.dismissed(account.id) else { return nil }
                let conflict = conflicts(account, pins: pins + found)
                let record = records.first {
                    $0.account.id == account.id && $0.account.key == account.key
                }
                return ServerCandidate(account: account, pinConflict: conflict, enrollment: record)
            }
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

    public static func shouldBrowseBonjour(
        body: NotchGeometry.Body, choosingSetupServer: Bool, preview: Bool
    ) -> Bool {
        guard !preview else { return false }
        switch body {
        case .pairing: return true
        case .setup: return choosingSetupServer
        default: return false
        }
    }

    public static func browseBonjour(
        body: NotchGeometry.Body,
        choosingSetupServer: Bool,
        preview: Bool,
        stream: () -> AsyncStream<[URL]> = bonjour,
        onUpdate: @escaping @Sendable ([URL]) async -> Void
    ) async {
        guard !Task.isCancelled,
              shouldBrowseBonjour(
                  body: body, choosingSetupServer: choosingSetupServer, preview: preview
              )
        else { return }
        let updates = stream()
        var last = Set<URL>()
        var update: Task<Void, Never>? = Task { await onUpdate([]) }
        for await endpoints in updates {
            guard !Task.isCancelled else { break }
            let next = Set(endpoints)
            guard next != last else { continue }
            last = next
            update?.cancel()
            update = Task { await onUpdate(endpoints) }
        }
        let finalUpdate = update
        await withTaskCancellationHandler {
            await finalUpdate?.value
        } onCancel: {
            finalUpdate?.cancel()
        }
    }

    public static func bonjour() -> AsyncStream<[URL]> {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_meatbox._tcp", domain: nil),
                                using: .tcp)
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
