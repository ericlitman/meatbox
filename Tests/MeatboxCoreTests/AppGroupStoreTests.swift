import Darwin
import Foundation
@testable import MeatboxCore
import os
import Testing

struct AppGroupStoreTests {
    @Test(arguments: [nil, "", "$(GROUP)", "group.$(PREFIX)", " group.example "])
    func declaration(raw: String?) {
        let group = AppGroupStorage.declaredIdentifier(from: raw)
        #expect(group == (raw == " group.example " ? "group.example" : nil))
    }

    @Test(arguments: [false, true])
    func unavailableContainerNeverRetiresLegacyData(unwritable: Bool) throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appending(path: "legacy")
        let file = root.appending(path: "file")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data().write(to: file)
        #expect(throws: AppGroupStorageError.self) {
            try AppGroupStorage.resolve(declaredGroup: "group.example",
                                        containerURL: { _ in unwritable ? file : nil },
                                        legacyRoot: legacy, allowMigration: true)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: legacy.path).isEmpty)
    }

    @Test(arguments: [false, true])
    func publicationIsOneWay(shared: Bool) throws {
        let root = testDirectory()
        let manager = FileManager.default
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            try? manager.removeItem(at: root)
            defaults.removePersistentDomain(forName: name)
        }
        let legacy = root.appending(path: "legacy")
        let container = root.appending(path: "group")
        let staged = container.appending(path: "Meatbox/staging-old")
        let list = try ["second", "first"].map {
            try ServerAccount(id: AccountId($0), name: $0, endpoint: URL(filePath: "/"), key: "")
        }
        let source = AccountDirectory(root: legacy, accountId: list[0].id)
        try seed(source)
        func resolve(_ migrate: Bool) throws -> AppGroupStorage {
            try AppGroupStorage.resolve(
                declaredGroup: shared ? "group.example" : nil, containerURL: { _ in container },
                legacyRoot: legacy, allowMigration: migrate, legacyDefaults: defaults
            )
        }
        if shared {
            try manager.createDirectory(at: staged, withIntermediateDirectories: true)
            defaults.set(Data("invalid".utf8), forKey: "accounts")
            #expect(throws: AppGroupStorageError.self) { try resolve(true) }
            #expect(manager.fileExists(atPath: source.directory.path))
            #expect(defaults.data(forKey: "accounts") != nil)
        }
        let encoded = try JSONEncoder().encode(list)
        defaults.set(encoded, forKey: "accounts")
        #expect(try !resolve(false).isPublished)
        #expect(defaults.data(forKey: "accounts") == encoded)
        let storage = try resolve(true)
        #expect(try storage.loadAccounts() == list)
        #expect(defaults.object(forKey: "accounts") == nil)
        #expect(!manager.fileExists(atPath: staged.path))
        #expect(manager.fileExists(atPath: source.directory.path) == !shared)
        let published = AccountDirectory(root: storage.root, accountId: list[0].id)
        try checkFiles(published, shared: shared)
        defaults.set(encoded, forKey: "accounts")
        try storage.saveAccounts([list[1]])
        #expect(try resolve(true).loadAccounts() == [list[1]])
        try storage.saveAccounts([])
        #expect(try resolve(true).loadAccounts().isEmpty)
    }

    private let files = ["inbox.json", "summaries.json", "drafts/one/1/draft.json", "blobs/image",
                         "pending-owner", "development-token"]

    private func seed(_ source: AccountDirectory) throws {
        let manager = FileManager.default
        for path in files {
            let url = source.directory.appending(path: path)
            try manager.createDirectory(at: url.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
        }
    }

    private func checkFiles(_ published: AccountDirectory, shared: Bool) throws {
        let manager = FileManager.default
        for path in files {
            let url = published.directory.appending(path: path)
            #expect(try Data(contentsOf: url) == Data(path.utf8))
            if shared, ["pending-owner", "development-token"].contains(path) {
                let attrs = try manager.attributesOfItem(atPath: url.path)
                #expect(attrs[.posixPermissions] as? Int == 0o600)
            }
        }
    }

    @Test func independentDescriptorExcludesAccountWrites() throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try AccountDirectory(root: root, accountId: AccountId("owner"))
        try account.coordinated {}
        let descriptor = open(account.lockFile.path, O_RDWR)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX) == 0)
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            started.signal()
            _ = try? account.coordinated { finished.signal() }
        }
        started.wait()
        #expect(finished.wait(timeout: .now() + 0.05) == .timedOut)
        try #require(flock(descriptor, LOCK_UN) == 0)
        #expect(finished.wait(timeout: .now() + 2) == .success)
    }

    @Test(arguments: ["queued", "receipt", "advanced", "revoked"])
    func heldPagePreservesConcurrentWrites(scenario: String) async throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try mixedRequests()[1]
        let other = try altered(request, field: "identity", key: "requestId",
                                value: .string("other"))
        let id = request.identity.requestId
        let owner = request.authority.recipientId
        let initial = snapshot([request, other])
        let server = ReplayTransport(initial, drops: 0)
        let directory = AccountDirectory(root: root, accountId: owner)
        let app = try SyncEngine(account: directory, transport: server)
        try await app.synchronize()
        let active = OSAllocatedUnfairLock(initialState: true)
        let reader = AccountDirectory(root: root, accountId: owner) {
            active.withLock { $0 }
        }
        let push = PushFixture(initial, account: owner)
        let service = try SyncEngine(account: reader, transport: push, settleOutgoing: false)
        await push.holdNextChanges()
        let pull = Task { try await service.pullOnly() }
        try await push.waitForChangeCall(1)
        let summary = CachedSummary(key: Data([1]), text: "Read the reply")
        var draft = DraftDocument(request: other, updatedAt: other.revision.updatedAt)
        draft.generalNote = "keep"
        try app.drafts.edit(draft)
        #expect(await app.saveSummary(summary, for: other.identity.requestId) { _, _ in true })
        switch scenario {
        case "revoked":
            active.withLock { $0 = false }
            try FileManager.default.removeItem(at: directory.directory)
        case "advanced":
            await server.compact(snapshot([other], cursor: 3), pages: [])
            try await app.synchronize()
        default:
            try await InboxActionController(engine: app).answer(.respond("send"), for: request)
            if scenario == "receipt" {
                try await app.synchronize()
            }
        }
        await push.release()
        if scenario == "revoked" {
            await #expect(throws: CancellationError.self) { try await pull.value }
            #expect(!FileManager.default.fileExists(atPath: directory.directory.path))
            return
        }
        try await pull.value
        try await checkResult(service, scenario: scenario, id: id, other: other, summary: summary)
    }

    private func checkResult(
        _ service: SyncEngine, scenario: String, id: RequestId, other: DecisionRequest,
        summary: CachedSummary
    ) async throws {
        let reader = service.drafts.account
        let cache = try await service.current().0
        #expect(cache.cursor == (scenario == "advanced" ? 3 : 1))
        #expect(cache.journal.count == (scenario == "queued" ? 1 : 0))
        if scenario == "receipt" {
            #expect(cache.requests[id]?.revision.state == .answered)
        }
        #expect(reader.loadSummaries()[other.identity.requestId.stringValue] == summary)
        let saved = try service.drafts.load(other.identity.requestId, revision: 1)
        #expect(saved?.draft.generalNote == "keep")
    }
}
