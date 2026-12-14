import CryptoKit
import Foundation
@testable import MeatboxCore
import Network
import os
import Testing

enum BlobReply: Sendable {
    case whole
    case interruptedOnce
    case empty
    case parked
    case ignoresRange
    case flood
}

final class UploadServer: Sendable {
    private let listener: NWListener
    private let held = OSAllocatedUnfairLock(initialState: [NWConnection]())
    private let parked = OSAllocatedUnfairLock(initialState: [NWConnection]())
    let moved = OSAllocatedUnfairLock(initialState: "")
    let ranges = OSAllocatedUnfairLock(initialState: [String]())
    let closed = OSAllocatedUnfairLock(initialState: 0)
    let sent = OSAllocatedUnfairLock(initialState: 0)
    static let floodSize = 32 * 1024 * 1024

    init(hang: Bool = false, blob: BlobReply = .whole) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let (held, parked, moved, ranges, closed, sent) = (held, parked, moved, ranges, closed,
                                                           sent)
        let mode = OSAllocatedUnfairLock(initialState: blob)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            if hang {
                held.withLock { $0.append(connection) }
                return
            }
            let blobs = Blobs(mode: mode, parked: parked, closed: closed, sent: sent)
            Self.read(connection, pending: Data(), moved: moved, ranges: ranges, blobs: blobs)
        }
    }

    deinit {
        listener.cancel()
        held.withLock { $0.forEach { $0.cancel() } }
        parked.withLock { $0.forEach { $0.cancel() } }
    }

    func release() {
        let waiting = parked.withLock { current in
            defer { current.removeAll() }
            return current
        }
        for connection in waiting {
            connection.send(content: Data("def".utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private struct Blobs: Sendable {
        let mode: OSAllocatedUnfairLock<BlobReply>
        let parked: OSAllocatedUnfairLock<[NWConnection]>
        let closed: OSAllocatedUnfairLock<Int>
        let sent: OSAllocatedUnfairLock<Int>
    }

    private static func reply(_ connection: NWConnection, _ head: String, _ body: String) {
        let text = "\(head)\r\nContent-Length: \(body.utf8.count)\r\n"
            + "X-Meatbox-Account-Id: synthetic\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func partly(_ connection: NWConnection, then: @escaping @Sendable () -> Void) {
        let text = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "X-Meatbox-Account-Id: synthetic\r\n\r\nabc"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in then() })
    }

    private static func flood(_ connection: NWConnection, sent: OSAllocatedUnfairLock<Int>) {
        let head = "HTTP/1.1 200 OK\r\nContent-Length: \(floodSize)\r\n"
            + "X-Meatbox-Account-Id: synthetic\r\nConnection: close\r\n\r\n"
        let chunk = Data(repeating: 7, count: 64 * 1024)
        @Sendable func next(_ remaining: Int) {
            guard remaining > 0 else { return }
            connection.send(content: chunk, completion: .contentProcessed { error in
                guard error == nil else { return }
                sent.withLock { $0 += chunk.count }
                next(remaining - chunk.count)
            })
        }
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in
            next(floodSize)
        })
    }

    private static func watch(_ connection: NWConnection, closed: OSAllocatedUnfairLock<Int>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, error in
            if done || error != nil {
                closed.withLock { $0 += 1 }
            }
        }
    }

    private static func blob(
        _ connection: NWConnection,
        _ request: String,
        _ blobs: Blobs
    ) -> String {
        let header = request.lowercased().firstMatch(of: /\r\nrange: ([^\r]*)/).map { String($0.1) }
        let mode = blobs.mode.withLock { current in
            defer { current = current == .interruptedOnce ? .whole : current }
            return current
        }
        guard let header, mode != .ignoresRange else {
            switch mode {
            case .whole, .ignoresRange: reply(connection, "HTTP/1.1 200 OK", "abcdef")
            case .empty: reply(connection, "HTTP/1.1 200 OK", "")
            case .flood: flood(connection, sent: blobs.sent)
            case .interruptedOnce:
                partly(connection) {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                        connection.cancel()
                    }
                }
            case .parked:
                blobs.parked.withLock { $0.append(connection) }
                partly(connection) { watch(connection, closed: blobs.closed) }
            }
            return header ?? ""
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
        blobs: Blobs
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            guard let data else { return }
            let bytes = pending + data
            let text = String(data: bytes, encoding: .utf8)
            let isGet = text?.hasPrefix("GET /v1/blobs/") == true
            if let request = text, isGet, request.contains("\r\n\r\n") {
                let header = blob(connection, request, blobs)
                ranges.withLock { $0.append(header) }
                return
            }
            guard let request = text,
                  let end = request.range(of: "\r\n\r\n"),
                  let length = request.lowercased().firstMatch(of: /content-length: (\d+)/),
                  request[end.upperBound...].utf8.count == Int(length.1)
            else {
                return read(connection, pending: bytes, moved: moved, ranges: ranges, blobs: blobs)
            }
            let start = request.hasPrefix("POST ") && request.contains("/v1/uploads/init ")
            let payload = Data(request[end.upperBound...].utf8)
            let upload = request.hasPrefix("PUT ") && request.contains("/v1/uploads/upl_shot ")
                && !request.lowercased().contains("content-range")
                && payload == Data("abcdef".utf8)
            let header = moved.withLock { $0 }
            if start, let digest = initDigest(payload) {
                let head = header.isEmpty ? "" : "\r\nX-Meatbox-Endpoint-Moved: \(header)"
                reply(connection, "HTTP/1.1 200 OK" + head, #"{"resolvedProjectId":"p1","uploads":"#
                    + #"[{"digest":"\#(digest)","expiresAt":"2030-01-01T00:00:00Z","#
                    + #""status":"uploadRequired","uploadId":"upl_shot"}]}"#)
            } else if upload {
                reply(connection, "HTTP/1.1 204 No Content", "")
            } else {
                reply(connection, "HTTP/1.1 400 Bad Request", #"{"code":"invalid"}"#)
            }
        }
    }

    private static func initDigest(_ payload: Data) -> String? {
        guard let fields = try? JSONDecoder().decode([String: JSONValue].self, from: payload),
              fields["operationKind"] == .string("buildCheck"),
              fields["project"] == .string("p1"),
              case let .array(files)? = fields["files"], files.count == 1,
              case let .object(file) = files[0],
              file["byteSize"] == .number(6), file["mediaType"] == .string("image/png"),
              case let .string(digest)? = file["digest"]
        else { return nil }
        return digest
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

struct UploadClient {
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
        media = try store.saveScreenshot(Data("abcdef".utf8))
        digest = media.digest
    }

    func upload() async throws -> AttachmentId {
        try await transport.uploadScreenshot(digest, project: ProjectId("p1"), from: store)
    }

    func attachments(limit: UInt64 = 1024) throws -> AttachmentStore {
        try AttachmentStore(transport: transport, byteLimit: limit)
    }

    func partial(_ text: String, size: UInt64 = 6) throws -> URL {
        let file = account.directory.appending(path: "partial")
            .appending(component: "\(digest.stringValue.suffix(64))-\(size)")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }

    func leasedBlob(_ text: String) throws -> PlaybackLease {
        let digest = try ContentDigest("sha256:" + SHA256.hash(data: Data(text.utf8)).hex)
        let lease = PlaybackLease(account.blob(digest))
        try FileManager.default.createDirectory(at: lease.url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: lease.url)
        return lease
    }
}

func cachedBytes(_ account: AccountDirectory) throws -> Int {
    try ["blobs", "partial", "playback"].reduce(0) { total, name in
        let folder = account.directory.appending(path: name)
        guard FileManager.default.fileExists(atPath: folder.path) else { return total }
        return try FileManager.default.contentsOfDirectory(at: folder,
                                                           includingPropertiesForKeys: nil)
            .reduce(total) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }
}

func progressStream() -> (AsyncStream<Int64>, @Sendable (Int64) -> Void) {
    let (stream, continuation) = AsyncStream.makeStream(of: Int64.self)
    return (stream, { continuation.yield($0) })
}

func reach(_ stream: AsyncStream<Int64>, _ count: Int64) async {
    for await value in stream where value >= count {
        return
    }
}
