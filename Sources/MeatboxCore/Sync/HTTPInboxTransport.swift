import CryptoKit
import Foundation

private struct Destination: Codable, Equatable {
    let url: URL
    let sequence: UInt64
    let publicKeyEd25519: String?
}

private extension HTTPURLResponse {
    func delivers(_ range: ClosedRange<UInt64>?, to file: URL) throws -> Bool {
        guard let range else { return statusCode == 200 }
        let prefix = "bytes \(range.lowerBound)-\(range.upperBound)/"
        guard statusCode == 206, let served = value(forHTTPHeaderField: "Content-Range"),
              served.hasPrefix(prefix) else { return false }
        let total = served.dropFirst(prefix.count)
        guard total == "*" || UInt64(total).map({ $0 > range.upperBound }) == true
        else { return false }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        return size.map(UInt64.init) == range.upperBound - range.lowerBound + 1
    }
}

extension RequestId {
    var isPathSegment: Bool {
        stringValue != "." && stringValue != ".."
    }
}

public actor HTTPInboxTransport: InboxTransport, DraftTransport {
    private let session: URLSession
    nonisolated let account: AccountDirectory?
    public nonisolated var accountId: AccountId? {
        account?.accountId
    }

    private let credentials: (any CredentialStore)?
    private let token: String?
    let key: Data?
    private var destination: Destination
    private var verifiedDestination: Destination?
    public private(set) var configVersion: UInt64?
    public var migrationSeq: UInt64 {
        destination.sequence
    }

    public var endpoint: URL {
        destination.url
    }

    public init(endpoint: URL) throws {
        account = nil
        credentials = nil
        token = nil
        key = nil
        destination = try Destination(url: EndpointMigration.normalized(endpoint), sequence: 0,
                                      publicKeyEd25519: nil)
        session = URLSession(configuration: .ephemeral)
    }

    public init(
        endpoint: URL,
        account: AccountDirectory,
        publicKeyEd25519: String,
        credentials: any CredentialStore,
        migrationSeq: UInt64 = 0
    ) throws {
        self.account = account
        self.credentials = credentials
        let token = try account.access { try credentials.token(for: account.accountId) }
        self.token = token
        key = try Data(base64URL: publicKeyEd25519)
        let saved = try token.map { account.endpointFile(for: $0) }.flatMap { file in
            try account.coordinated { try account.load(Destination.self, at: file) }
        }
        destination = try saved.flatMap { $0.publicKeyEd25519 == publicKeyEd25519 ? $0 : nil }
            ?? Destination(url: EndpointMigration.normalized(endpoint), sequence: migrationSeq,
                           publicKeyEd25519: publicKeyEd25519)
        session = URLSession(configuration: .ephemeral)
    }

    public func stop() {
        session.invalidateAndCancel()
    }

    func request(
        _ path: String,
        method: String = "GET",
        body: Data? = nil,
        query: [URLQueryItem] = [],
        authenticated: Bool = true
    ) async throws -> URLRequest {
        if authenticated, destination != verifiedDestination {
            _ = try checkCredential()
            _ = try await verifyIdentity()
            verifiedDestination = destination
        }
        let url = endpoint.appending(path: path)
        var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query))
        request.httpMethod = method
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if authenticated {
            let token = try checkCredential()
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("1", forHTTPHeaderField: "X-Meatbox-Schema-Version")
        }
        return request
    }

    private func checkCredential() throws -> String {
        guard let account, let credentials, let token,
              try account.access({ try credentials.token(for: account.accountId) }) == token
        else { throw URLError(.userAuthenticationRequired) }
        return token
    }

    func resource(
        _ id: RequestId,
        _ operation: String,
        method: String = "GET",
        body: Data? = nil,
        query: [URLQueryItem] = []
    ) async throws -> URLRequest {
        guard id.isPathSegment else { throw URLError(.badURL) }
        var result = try await request("v1/requests", method: method, body: body)
        let url = endpoint.appending(path: "v1/requests").appending(component: id.stringValue)
            .appending(component: operation)
        result.url = query.isEmpty ? url : url.appending(queryItems: query)
        return result
    }

    func revision(_ id: RequestId, number: UInt32) async throws -> DecisionRequest {
        struct Detail: Decodable {
            let request: VersionedDecisionRequest
        }
        var call = try await resource(id, "revisions")
        call.url = call.url?.appending(component: String(number))
        let (data, _) = try await send(call)
        guard case let .supported(original) = try JSONDecoder().decode(Detail.self, from: data)
            .request
        else { throw InboxError.invalidAction("Update Meatbox") }
        return original
    }

    private func verified(
        _ response: URLResponse,
        for request: URLRequest,
        sentTo origin: Destination
    ) async throws -> HTTPURLResponse {
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard request.value(forHTTPHeaderField: "Authorization") != nil else { return http }
        guard let account, key != nil, token != nil else { throw InboxError.wrongAccount }
        guard http.statusCode != 401 else { throw InboxError.rejected(401, "unauthorized") }
        guard http.value(forHTTPHeaderField: "X-Meatbox-Account-Id") == account.accountId
            .stringValue
        else {
            guard http.statusCode < 500 else {
                throw InboxError.rejected(http.statusCode, "http_error")
            }
            throw InboxError.wrongAccount
        }
        if let header = http.value(forHTTPHeaderField: "X-Meatbox-Endpoint-Moved") {
            try await follow(header, from: (origin.url, origin.sequence))
        }
        if let version = http.value(forHTTPHeaderField: "X-Meatbox-Config-Version") {
            configVersion = UInt64(version)
        }
        return http
    }
}

public extension HTTPInboxTransport {
    internal func follow(_ header: String, from origin: (url: URL, sequence: UInt64)) async throws {
        guard let account, let key, let token else { throw InboxError.wrongAccount }
        let move = try EndpointMigration.verify(header, publicKey: key, account: account.accountId,
                                                current: origin, now: Date())
        guard move.seq > destination.sequence else { return }
        guard let url = URL(string: move.toEndpoint),
              try EndpointMigration.normalized(url) == url else { throw URLError(.badURL) }
        let probe = try HTTPInboxTransport(endpoint: url)
        let identity = try await probe.verifyIdentity()
        guard identity.id == account.accountId, identity.key == key.base64URL
        else { throw InboxError.wrongAccount }
        try account.coordinated {
            let file = account.endpointFile(for: token)
            guard try credentials?.token(for: account.accountId) == token,
                  move.seq > destination.sequence else { return }
            let stored = try account.load(Destination.self, at: file)
            if let saved = stored, saved.sequence >= move.seq {
                guard saved.publicKeyEd25519 == identity.key else { throw InboxError.wrongAccount }
                destination = saved
            } else {
                let next = Destination(url: url, sequence: move.seq, publicKeyEd25519: identity.key)
                try account.write(next, to: file)
                destination = next
            }
            verifiedDestination = nil
            configVersion = nil
        }
    }

    internal func sendOptional(_ request: URLRequest, accepting: Int = 200) async throws -> Data? {
        let origin = destination
        let (data, response) = try await session.data(for: request, delegate: TransferDelegate())
        let http = response as? HTTPURLResponse
        if http?.statusCode == 404, http?.value(forHTTPHeaderField: "X-Meatbox-Account-Id") == nil {
            return nil
        }
        let status = try await verified(response, for: request, sentTo: origin).statusCode
        guard status == accepting else { throw InboxError.rejected(status, "http_error") }
        return data
    }

    internal func send(
        _ request: URLRequest, accepting: Set<Int> = [200], file: URL? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let origin = destination
        let (data, response) = if let file {
            try await session.upload(for: request, fromFile: file, delegate: TransferDelegate())
        } else {
            try await session.data(for: request, delegate: TransferDelegate())
        }
        let http = try await verified(response, for: request, sentTo: origin)
        guard !accepting.contains(http.statusCode) else { return (data, http) }
        let failure = try? JSONDecoder().decode(FailureBody.self, from: data)
        switch (http.statusCode, failure?.code) {
        case (410, "cursor_expired"): throw InboxError.cursorExpired
        case (409, "draft_conflict"):
            throw try JSONDecoder().decode(DraftConflict.self, from: data)
        case (409, "already_answered"), (409, "expired"), (409, "stale_revision"):
            if let failure, let revision = failure.currentRevision {
                throw InboxError.conflict(failure.code, revision, failure.winningOutcome)
            }
        case (422, "validation_failed") where failure?.issues?.first?.code == "outdated_image":
            throw InboxError.rejected(422, "outdated_image")
        default: break
        }
        throw InboxError.rejected(http.statusCode, failure?.code ?? "http_error")
    }

    internal func read<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, _) = try await send(request)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func ensureConversation(for requestId: RequestId) async throws -> URL {
        struct ConversationResponse: Decodable {
            let threadUrl: String
        }
        let call = try await resource(requestId, "conversation", method: "POST",
                                      body: Data("{}".utf8))
        let response: ConversationResponse = try await read(call)
        guard let url = InboxActionController.conversationURL(response.threadUrl)
        else { throw URLError(.badServerResponse) }
        return url
    }

    func health() async throws -> MeatboxRuntime.LocalHealth {
        try await read(request("health", authenticated: false))
    }

    func sessionInfo() async throws -> AccountSession {
        let result: AccountSession = try await read(request("v1/session"))
        guard result.accountId == accountId, result.publicKeyEd25519 == key?.base64URL,
              result.credentialKind == "owner_device", result.allowAllProjects,
              result.allowedOperations.contains(where: { $0 == "*" || $0 == "manage" }),
              token?.hasPrefix("mbx_owner_device_\(result.credentialId).") == true
        else { throw InboxError.wrongAccount }
        return result
    }

    func config(etag: String? = nil) async throws -> (config: InboxConfig, etag: String)? {
        var call = try await request("v1/config")
        call.setValue(etag, forHTTPHeaderField: "If-None-Match")
        let (data, http) = try await send(call, accepting: [200, 304])
        if http.statusCode == 304 {
            return nil
        }
        let config = try JSONDecoder().decode(InboxConfig.self, from: data)
        guard config.accountId == account?.accountId else { throw InboxError.wrongAccount }
        guard let tag = http.value(forHTTPHeaderField: "ETag")
        else { throw URLError(.badServerResponse) }
        return (config, tag)
    }

    func snapshot() async throws -> SyncSnapshot {
        try await read(request("v1/sync/snapshot"))
    }

    func changes(cursor: UInt64) async throws -> SyncPage {
        try await read(request("v1/sync", query: [
            URLQueryItem(name: "cursor", value: String(cursor)),
            URLQueryItem(name: "limit", value: "500"),
        ]))
    }

    func submit(_ pending: PendingSubmission) async throws -> SubmissionReceipt {
        var call = try await resource(
            pending.requestId,
            pending.route,
            method: "POST",
            body: pending.body()
        )
        call.setValue(pending.key.stringValue, forHTTPHeaderField: "Idempotency-Key")
        return try await read(call)
    }

    func download(
        _ digest: ContentDigest,
        range: ClosedRange<UInt64>? = nil,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> URL {
        var call = try await request("v1/blobs/\(digest.stringValue.suffix(64))")
        if let range {
            call.setValue(
                "bytes=\(range.lowerBound)-\(range.upperBound)",
                forHTTPHeaderField: "Range"
            )
        }
        let delegate = TransferDelegate(progress: progress)
        let origin = destination
        let (url, response) = try await session.download(for: call, delegate: delegate)
        do {
            let http = try await verified(response, for: call, sentTo: origin)
            guard try http.delivers(range, to: url) else {
                throw InboxError.rejected(http.statusCode, "blob")
            }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

extension HTTPInboxTransport {
    func blob(_ digest: ContentDigest, from offset: UInt64) async throws -> BlobBody {
        var call = try await request("v1/blobs/\(digest.stringValue.suffix(64))")
        if offset > 0 {
            call.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        let origin = destination
        let (events, continuation) = AsyncThrowingStream.makeStream(of: BlobEvent.self)
        let task = session.dataTask(with: call)
        let flow = BlobFlow(task)
        task.delegate = BlobDelegate(continuation, flow: flow)
        continuation.onTermination = { _ in task.cancel() }
        task.resume()
        var iterator = events.makeAsyncIterator()
        guard case let .response(response)? = try await iterator.next() else {
            throw CancellationError()
        }
        let http = try await verified(response, for: call, sentTo: origin)
        switch http.statusCode {
        case 206:
            return try BlobBody(start: offset, declaredLength: http.servedRange(from: offset),
                                events: events, flow: flow)
        case 200:
            let length = http.expectedContentLength
            return BlobBody(start: 0, declaredLength: length >= 0 ? UInt64(length) : nil,
                            events: events, flow: flow)
        default:
            throw InboxError.rejected(http.statusCode, "blob")
        }
    }
}

public extension HTTPInboxTransport {
    nonisolated var tokenHash: String? {
        token.map { SHA256.hash(data: Data($0.utf8)).hex }
    }

    static func authorize(
        _ token: String,
        at endpoint: URL,
        key: String,
        account: AccountDirectory,
        credentials: any CredentialStore,
        migrationSeq: UInt64 = 0
    ) throws {
        _ = try Data(base64URL: key)
        let destination = try Destination(url: EndpointMigration.normalized(endpoint),
                                          sequence: migrationSeq, publicKeyEd25519: key)
        try account.coordinated {
            try account.write(destination, to: account.endpointFile(for: token))
            try credentials.setToken(token, for: account.accountId)
        }
    }
}
