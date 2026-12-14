import CryptoKit
import Foundation
@testable import MeatboxCore
import Network
import os
import TearPBT
import Testing

private func buildRequest() throws -> DecisionRequest {
    try #require(mixedRequests().first {
        if case .buildCheck = $0.interaction {
            return true
        }
        return false
    })
}

private func build(_ number: String) -> BuildCheckSpec {
    BuildCheckSpec(requiredBuild: number, checks: [
        BuildCheck(id: "launch", label: "Launch"),
        BuildCheck(id: "map", label: "Show map"),
    ], previousLaterFromBuild: nil, appLinkUrl: "https://testflight.apple.com/join/example")
}

@Test func buildTransitions() throws {
    let request = try buildRequest()
    let spec = build("12.4")
    let actions = Gen.array(Gen.int(in: 0 ... 10), minLength: 16, maxLength: 48)
    try checkProperty(actions, seed: 23) { context, commands in
        var engine = try DeviceCheckEngine(spec: spec)
        engine.observe("12.4")
        var expected = [CheckStatus.untouched, .untouched]
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        for action in commands {
            switch action {
            case 0 ... 7:
                let status = [CheckStatus.untouched, .later, .pass, .fail][action % 4]
                let index = action / 4
                expected[index] = status
                engine.mark(spec.checks[index].id, status)
            case 8:
                try draft.setReview(engine.progress)
                engine = try DeviceCheckEngine(spec: spec, draft: draft.synced)
            case 9:
                engine.observe("12.3")
                engine.mark("launch", .pass)
                try context.assert(engine.answer(.approved) == nil)
                engine.observe("12.4")
            default:
                try context.assert(engine.spec.testFlightLink?.scheme == "https")
            }
            try context.assert(engine.answer(.later)?.checks.map(\.result) == expected)
            try context.assert((engine.answer(.approved) != nil) == (expected == [.pass, .pass]))
        }
    }
}

@Test func screenshotAndBuildReplacement() throws {
    let request = try buildRequest()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let bytes = Data("synthetic screenshot".utf8)
    let digest = try store.saveScreenshot(bytes)
    var engine = try DeviceCheckEngine(spec: build("12.4"))
    engine.observe("12.4")
    engine.mark("launch", .pass)
    engine.mark("map", .later)
    engine.screenshot(digest, for: "map")
    #expect(engine.answer(.later) == nil)
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try draft.setReview(engine.progress)
    try store.edit(draft)
    let reopened = DraftFileStore(account: account)
    let record = try #require(try reopened.load(draft.requestId, revision: draft.baseRevision))
    let old = try DeviceCheckEngine(spec: build("12.4"), draft: record.draft)
    #expect(try reopened.screenshot(#require(old.result(for: "map").screenshot)) == bytes)
    var new = try DeviceCheckEngine(spec: build("12.5"), draft: record.draft)
    new.observe("12.5")
    #expect(new.result(for: "launch").status == .untouched)
    #expect(new.resultsByBuild["12.4"]?["launch"]?.status == .pass)
    #expect(new.previousLater == ["12.4"])
    new.mark("launch", .pass)
    new.mark("map", .pass)
    new.screenshot(digest, for: "map")
    try new.uploaded(AttachmentId("old"), digest: digest, build: "12.4", check: "map")
    #expect(new.answer(.approved) == nil)
    new.screenshot(nil, for: "map")
    #expect(new.answer(.approved)?.checks.last?.attachmentIds == [])
}

@Test func terminalRequestsCannotRemainPinned() throws {
    let request = try buildRequest()
    guard case let .buildCheck(spec) = request.interaction else { throw InboxError.invalidMedia }
    var engine = try DeviceCheckEngine(spec: spec)
    engine.observe(spec.requiredBuild)
    engine.mark(spec.checks[0].id, .later)
    let now = request.revision.updatedAt.date
    let snapshot = DeviceCheckActivitySnapshot(request: request, engine: engine, now: now)
    #expect(snapshot?.checked == 0)
    for state in [RequestState.answered, .cancelled, .expired, .superseded, .handledElsewhere] {
        let terminal = request.updating(state)
        #expect(DeviceCheckActivitySnapshot(request: terminal, engine: engine, now: now) == nil)
    }
}

private final class UploadServer: Sendable {
    private let listener: NWListener
    private let held = OSAllocatedUnfairLock(initialState: [NWConnection]())
    let moved = OSAllocatedUnfairLock(initialState: "")
    let ranges = OSAllocatedUnfairLock(initialState: [String]())

    init(hang: Bool = false) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let (held, moved, ranges) = (held, moved, ranges)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            if hang {
                held.withLock { $0.append(connection) }
                return
            }
            Self.read(connection, pending: Data(), moved: moved, ranges: ranges)
        }
    }

    deinit {
        listener.cancel()
        held.withLock { $0.forEach { $0.cancel() } }
    }

    private static func reply(_ connection: NWConnection, _ head: String, _ body: String) {
        let text = "\(head)\r\nContent-Length: \(body.utf8.count)\r\n"
            + "X-Meatbox-Account-Id: synthetic\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func blob(_ connection: NWConnection, _ request: String) -> String {
        let header = request.lowercased().firstMatch(of: /\r\nrange: ([^\r]*)/).map { String($0.1) }
        guard let header else {
            reply(connection, "HTTP/1.1 200 OK", "abcdef")
            return ""
        }
        guard let start = header.wholeMatch(of: /bytes=([0-5])-/).flatMap({ Int($0.1) }) else {
            reply(connection, "HTTP/1.1 416 Range Not Satisfiable", "")
            return header
        }
        reply(connection, "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-5/6",
              String("abcdef".dropFirst(start)))
        return header
    }

    private static func read(
        _ connection: NWConnection,
        pending: Data,
        moved: OSAllocatedUnfairLock<String>,
        ranges: OSAllocatedUnfairLock<[String]>
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            guard let data else { return }
            let bytes = pending + data
            let text = String(data: bytes, encoding: .utf8)
            let isGet = text?.hasPrefix("GET /v1/blobs/") == true
            if let request = text, isGet, request.contains("\r\n\r\n") {
                let header = blob(connection, request)
                ranges.withLock { $0.append(header) }
                return
            }
            guard let request = text,
                  let end = request.range(of: "\r\n\r\n"),
                  let length = request.lowercased().firstMatch(of: /content-length: (\d+)/),
                  request[end.upperBound...].utf8.count == Int(length.1)
            else { return read(connection, pending: bytes, moved: moved, ranges: ranges) }
            let start = request.hasPrefix("POST ") && request.contains("/v1/uploads/init ")
            let upload = request.hasPrefix("PUT ") && request.contains("/v1/uploads/shot ")
            let range = request.contains("bytes 3-5/6")
            let payload = Data(request[end.upperBound...].utf8)
            let fields = try? JSONDecoder().decode([String: JSONValue].self, from: payload)
            let header = moved.withLock { $0 }
            if start, fields?["mediaType"] == .string("image/png") {
                let head = header.isEmpty ? "" : "\r\nX-Meatbox-Endpoint-Moved: \(header)"
                reply(connection, "HTTP/1.1 200 OK" + head, #"{"uploadId":"shot","offset":3}"#)
            } else if upload, range, request.hasSuffix("def") {
                reply(connection, "HTTP/1.1 200 OK", #"{"attachmentId":"saved"}"#)
            } else {
                reply(connection, "HTTP/1.1 200 OK", "{}")
            }
        }
    }

    func start() async throws -> URL {
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(with: Result { try #require(listener.port) })
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
        return try #require(URL(string: "http://127.0.0.1:\(port.rawValue)"))
    }
}

private struct UploadClient {
    let transport: HTTPInboxTransport
    let account: AccountDirectory
    let credentials = InMemoryCredentialStore()
    let store: DraftFileStore
    let digest: ContentDigest
    let media: PresentMedia

    init(_ endpoint: URL, root: URL, key: Data = Data(repeating: 1, count: 32)) throws {
        account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
        credentials.setToken("synthetic", for: account.accountId)
        transport = try HTTPInboxTransport(endpoint: endpoint, account: account,
                                           publicKeyEd25519: key.base64URL,
                                           credentials: credentials)
        store = DraftFileStore(account: account)
        digest = try store.saveScreenshot(Data("abcdef".utf8))
        media = PresentMedia(digest: digest, byteSize: MediaCount(milliseconds: 6))
    }

    func partial(_ text: String) throws {
        let folder = account.directory.appending(path: "partial")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appending(component: String(digest.stringValue
                .suffix(64))))
    }
}

@Test func screenshotTransferResumesFromServerOffset() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let result = try await client.transport.uploadScreenshot(client.digest, from: client.store)
    #expect(result.stringValue == "saved")
    for partial in ["abc", "abcdefgh"] {
        try client.partial(partial)
        let resumed = try await client.transport.resumeDownload(client.media) { _ in }
        #expect(try Data(contentsOf: resumed) == Data("abcdef".utf8), "\(partial)")
    }
    #expect(server.ranges.withLock { $0 } == ["bytes=3-", ""])
}

@Test func attachmentStoreResumesPartialMedia() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    try client.partial("abc")
    let store = try AttachmentStore(transport: client.transport, byteLimit: 1024)
    let file = try await store.file(for: client.media)
    #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
    #expect(server.ranges.withLock { $0 } == ["bytes=3-"])
}

@Test func screenshotUploadFollowsSignedEndpointMove() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32))
    let endpoint = try await server.start()
    let move = try EndpointMigration(
        accountId: AccountId("synthetic"),
        fromEndpoint: EndpointMigration.normalized(endpoint).absoluteString,
        toEndpoint: endpoint.absoluteString + "/moved",
        issuedAt: Date().ISO8601Format(),
        expiresAt: Date().addingTimeInterval(600).ISO8601Format(),
        seq: 1
    )
    let body = try Data(JSONValue(encoding: move).canonicalJSON().utf8)
    let signature = try key.signature(for: Data("meatbox-endpoint-migration-v1\n".utf8) + body)
    server.moved.withLock { $0 = body.base64URL + "." + signature.base64URL }
    let client = try UploadClient(endpoint, root: root, key: key.publicKey.rawRepresentation)
    let result = try await client.transport.uploadScreenshot(client.digest, from: client.store)
    #expect(result.stringValue == "saved")
    #expect(await client.transport.endpoint.absoluteString == move.toEndpoint)
}

@Test func stoppingTransportCancelsScreenshotUpload() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(hang: true)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let upload = Task {
        try await client.transport.uploadScreenshot(client.digest, from: client.store)
    }
    try await Task.sleep(for: .milliseconds(300))
    await client.transport.stop()
    let elapsed = await ContinuousClock().measure { _ = await upload.result }
    #expect(elapsed < .seconds(5))
    #expect(await (try? upload.value) == nil)
}

@Test func screenshotReceiptFollowsCapturedBuild() throws {
    var engine = try DeviceCheckEngine(spec: build("12.4"))
    engine.observe("12.4")
    let digest = try ContentDigest("sha256:" + String(repeating: "b", count: 64))
    engine.screenshot(digest, for: "map")
    engine.observe("12.5")
    try engine.uploaded(AttachmentId("shot"), digest: digest, build: "12.4", check: "map")
    #expect(try engine.resultsByBuild["12.4"]?["map"]?.attachmentId == AttachmentId("shot"))
    #expect(engine.result(for: "map").attachmentId == nil)
}

@Test func appLinkRejectsUnencodedCharacters() {
    let links = [("https://testflight.apple.com/join/ex ample", false),
                 ("https://testflight.apple.com/join/example", true),
                 ("itms-beta://beta.itunes.apple.com/v1/app/1", true),
                 ("https://user@testflight.apple.com/join/example", false)]
    for (link, valid) in links {
        let spec = BuildCheckSpec(requiredBuild: "1", checks: [], previousLaterFromBuild: nil,
                                  appLinkUrl: link)
        #expect((spec.testFlightLink != nil) == valid, "\(link)")
    }
}
