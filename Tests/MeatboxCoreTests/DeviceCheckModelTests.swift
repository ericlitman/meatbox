import Foundation
@testable import MeatboxCore
import Network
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

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Self.read(connection, pending: Data())
        }
    }

    deinit { listener.cancel() }

    private static func read(_ connection: NWConnection, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            guard let data else { return }
            let bytes = pending + data
            let text = String(data: bytes, encoding: .utf8)
            let isGet = text?.hasPrefix("GET /v1/blobs/") == true
            if let request = text, isGet, request.contains("\r\n\r\n") {
                let content = request.lowercased().contains("range: bytes=3-5") ? "def" : "bad"
                let ranged = """
                HTTP/1.1 206 Partial Content\r
                Content-Length: 3\r
                Content-Range: bytes 3-5/6\r
                X-Meatbox-Account-Id: synthetic\r
                Connection: close\r
                \r
                \(content)
                """
                connection.send(content: Data(ranged.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }
            guard let request = String(data: bytes, encoding: .utf8),
                  let end = request.range(of: "\r\n\r\n"),
                  let length = request.lowercased().firstMatch(of: /content-length: (\d+)/),
                  request[end.upperBound...].utf8.count == Int(length.1)
            else { return read(connection, pending: bytes) }
            let start = request.hasPrefix("POST /v1/uploads/init ")
            let upload = request.hasPrefix("PUT /v1/uploads/shot ")
            let range = request.contains("bytes 3-5/6")
            let payload = Data(request[end.upperBound...].utf8)
            let fields = try? JSONDecoder().decode([String: JSONValue].self, from: payload)
            let response = if start, fields?["mediaType"] == .string("image/png") {
                #"{"uploadId":"shot","offset":3}"#
            } else if upload, range, request.hasSuffix("def") {
                #"{"attachmentId":"saved"}"#
            } else {
                "{}"
            }
            let reply = """
            HTTP/1.1 200 OK\r
            Content-Length: \(response.utf8.count)\r
            X-Meatbox-Account-Id: synthetic\r
            Connection: close\r
            \r
            \(response)
            """
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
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

@Test func screenshotTransferResumesFromServerOffset() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    let credentials = InMemoryCredentialStore()
    credentials.setToken("synthetic", for: account.accountId)
    let transport = try await HTTPInboxTransport(endpoint: server.start(), account: account,
                                                 publicKeyEd25519: Data(repeating: 1, count: 32)
                                                     .base64URL, credentials: credentials)
    let store = DraftFileStore(account: account)
    let digest = try store.saveScreenshot(Data("abcdef".utf8))
    let result = try await transport.uploadScreenshot(digest, from: store, credentials: credentials)
    #expect(result.stringValue == "saved")
    let folder = account.directory.appending(path: "partial")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let partial = folder.appending(component: String(digest.stringValue.suffix(64)))
    try Data("abc".utf8).write(to: partial)
    let media = PresentMedia(digest: digest, byteSize: MediaCount(milliseconds: 6))
    let resumed = try await transport.resumeDownload(media) { _ in }
    #expect(try Data(contentsOf: resumed) == Data("abcdef".utf8))
}
