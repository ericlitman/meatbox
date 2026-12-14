import CryptoKit
import Foundation
@testable import MeatboxCore
import Network
import os
import Testing

private enum BlobReply: Sendable {
    case whole
    case interruptedOnce
    case empty
}

private final class UploadServer: Sendable {
    private let listener: NWListener
    private let held = OSAllocatedUnfairLock(initialState: [NWConnection]())
    let moved = OSAllocatedUnfairLock(initialState: "")
    let ranges = OSAllocatedUnfairLock(initialState: [String]())

    init(hang: Bool = false, blob: BlobReply = .whole) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let (held, moved, ranges) = (held, moved, ranges)
        let mode = OSAllocatedUnfairLock(initialState: blob)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            if hang {
                held.withLock { $0.append(connection) }
                return
            }
            Self.read(connection, pending: Data(), moved: moved, ranges: ranges, mode: mode)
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

    private static func blob(
        _ connection: NWConnection,
        _ request: String,
        mode: OSAllocatedUnfairLock<BlobReply>
    ) -> String {
        let header = request.lowercased().firstMatch(of: /\r\nrange: ([^\r]*)/).map { String($0.1) }
        guard let header else {
            switch mode.withLock({ current in
                defer { current = current == .interruptedOnce ? .whole : current }
                return current
            }) {
            case .whole: reply(connection, "HTTP/1.1 200 OK", "abcdef")
            case .empty: reply(connection, "HTTP/1.1 200 OK", "")
            case .interruptedOnce:
                let text = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n"
                    + "Content-Type: application/octet-stream\r\n"
                    + "X-Meatbox-Account-Id: synthetic\r\n\r\nabc"
                connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                        connection.cancel()
                    }
                })
            }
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
        ranges: OSAllocatedUnfairLock<[String]>,
        mode: OSAllocatedUnfairLock<BlobReply>
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            guard let data else { return }
            let bytes = pending + data
            let text = String(data: bytes, encoding: .utf8)
            let isGet = text?.hasPrefix("GET /v1/blobs/") == true
            if let request = text, isGet, request.contains("\r\n\r\n") {
                let header = blob(connection, request, mode: mode)
                ranges.withLock { $0.append(header) }
                return
            }
            guard let request = text,
                  let end = request.range(of: "\r\n\r\n"),
                  let length = request.lowercased().firstMatch(of: /content-length: (\d+)/),
                  request[end.upperBound...].utf8.count == Int(length.1)
            else {
                return read(connection, pending: bytes, moved: moved, ranges: ranges, mode: mode)
            }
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

@Test func interruptedDownloadResumesFromReceivedBytes() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .interruptedOnce)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let interrupted = try? await client.transport.resumeDownload(client.media) { _ in }
    #expect(interrupted == nil)
    let partial = client.account.directory.appending(path: "partial")
        .appending(component: String(client.digest.stringValue.suffix(64)))
    #expect(try Data(contentsOf: partial) == Data("abc".utf8))
    let resumed = try await client.transport.resumeDownload(client.media) { _ in }
    #expect(try Data(contentsOf: resumed) == Data("abcdef".utf8))
    #expect(server.ranges.withLock { $0 } == ["", "bytes=3-"])
}

@Test func emptyDownloadFailsAfterOneRequest() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .empty)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    await #expect(throws: InboxError.invalidMedia) {
        try await client.transport.resumeDownload(client.media) { _ in }
    }
    #expect(server.ranges.withLock { $0 } == [""])
}

@Test func concurrentMissesShareOneDownload() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try AttachmentStore(transport: client.transport, byteLimit: 1024)
    async let first = store.file(for: client.media)
    async let second = store.file(for: client.media)
    let files = try await [first, second]
    for file in files {
        #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
    }
    #expect(server.ranges.withLock { $0 } == [""])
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
