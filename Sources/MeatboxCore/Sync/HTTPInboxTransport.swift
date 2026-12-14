import CryptoKit
import Foundation

final class TransferDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct FailureBody: Decodable {
    let code: String
    let currentRevision: UInt32?
    let winningOutcome: TerminalOutcome?
}

private struct Destination: Codable {
    let url: URL
    let sequence: UInt64
    let publicKeyEd25519: String?
}

private extension HTTPURLResponse {
    func servedLength(from start: UInt64?) throws -> UInt64? {
        guard let start else {
            guard statusCode == 200 else { throw InboxError.rejected(statusCode, "blob") }
            return nil
        }
        guard statusCode == 206, let served = value(forHTTPHeaderField: "Content-Range"),
              let parts = served.wholeMatch(of: /bytes ([0-9]+)-([0-9]+)\/([0-9]+|\*)/),
              UInt64(parts.1) == start, let last = UInt64(parts.2), last >= start,
              parts.3 == "*" || UInt64(parts.3).map({ $0 > last }) == true
        else { throw InboxError.rejected(statusCode, "blob") }
        let (length, overflow) = (last - start).addingReportingOverflow(1)
        guard !overflow else { throw InboxError.invalidMedia }
        return length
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
    private let key: Data?
    private var destination: Destination
    public private(set) var configVersion: UInt64?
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
        credentials: any CredentialStore
    ) throws {
        self.account = account
        self.credentials = credentials
        token = try account.access { try credentials.token(for: account.accountId) }
        key = try Data(base64URL: publicKeyEd25519)
        let file = account.directory.appending(component: "endpoint.json")
        let saved = try account.access { try account.load(Destination.self, at: file) }
        destination = try saved.flatMap { $0.publicKeyEd25519 == publicKeyEd25519 ? $0 : nil }
            ?? Destination(url: EndpointMigration.normalized(endpoint), sequence: 0,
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
    ) throws -> URLRequest {
        let url = endpoint.appending(path: path)
        var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query))
        request.httpMethod = method
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if authenticated {
            guard let account, let credentials, let token,
                  try account.access({ try credentials.token(for: account.accountId) }) == token
            else { throw URLError(.userAuthenticationRequired) }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("1", forHTTPHeaderField: "X-Meatbox-Schema-Version")
        }
        return request
    }

    private func resource(
        _ id: RequestId,
        _ operation: String,
        method: String = "GET",
        body: Data? = nil,
        query: [URLQueryItem] = []
    ) throws -> URLRequest {
        guard id.isPathSegment else { throw URLError(.badURL) }
        var result = try request("v1/requests", method: method, body: body)
        let url = endpoint.appending(path: "v1/requests").appending(component: id.stringValue)
            .appending(component: operation)
        result.url = query.isEmpty ? url : url.appending(queryItems: query)
        return result
    }

    private func verified(
        _ response: URLResponse,
        for request: URLRequest,
        sentTo origin: Destination
    ) throws -> HTTPURLResponse {
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard request.value(forHTTPHeaderField: "Authorization") != nil else { return http }
        guard let account, let key,
              http.value(forHTTPHeaderField: "X-Meatbox-Account-Id") == account.accountId
              .stringValue
        else { throw InboxError.wrongAccount }
        try account.access {
            if let header = http.value(forHTTPHeaderField: "X-Meatbox-Endpoint-Moved") {
                let move = try EndpointMigration.verify(header, publicKey: key,
                                                        account: account.accountId,
                                                        current: (origin.url, origin.sequence),
                                                        now: Date())
                guard let url = URL(string: move.toEndpoint) else { throw URLError(.badURL) }
                if move.seq > destination.sequence {
                    let next = try Destination(
                        url: EndpointMigration.normalized(url),
                        sequence: move.seq,
                        publicKeyEd25519: destination.publicKeyEd25519
                    )
                    try account.write(next, to: account.directory
                        .appending(component: "endpoint.json"))
                    destination = next
                }
            }
            if let version = http.value(forHTTPHeaderField: "X-Meatbox-Config-Version") {
                configVersion = UInt64(version)
            }
        }
        return http
    }

    func send(
        _ request: URLRequest, accepting: Set<Int> = [200]
    ) async throws -> (Data, HTTPURLResponse) {
        let origin = destination
        let (data, response) = try await session.data(for: request, delegate: TransferDelegate())
        let http = try verified(response, for: request, sentTo: origin)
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
        default: break
        }
        throw InboxError.rejected(http.statusCode, failure?.code ?? "http_error")
    }

    private func read<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, _) = try await send(request)
        return try JSONDecoder().decode(T.self, from: data)
    }

    public func health() async throws -> MeatboxRuntime.LocalHealth {
        try await read(request("health", authenticated: false))
    }

    public func sessionInfo() async throws -> AccountSession {
        let result: AccountSession = try await read(request("v1/session"))
        guard result.accountId == account?.accountId else { throw InboxError.wrongAccount }
        return result
    }

    public func config(etag: String? = nil) async throws -> (config: InboxConfig, etag: String)? {
        var call = try request("v1/config")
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

    public func inspect(_ code: PairingCode) async throws -> PairingOffer {
        try await read(request("v1/pair/inspect", method: "POST",
                               body: JSONEncoder().encode(code.fields), authenticated: false))
    }

    public func exchange(
        _ code: PairingCode,
        deviceName: String,
        deviceId: DeviceId? = nil
    ) async throws -> PairedAccount {
        var fields = code.fields
        fields["deviceName"] = deviceName
        fields["deviceId"] = deviceId?.stringValue
        return try await read(request("v1/pair/exchange", method: "POST",
                                      body: JSONEncoder().encode(fields), authenticated: false))
    }

    public func snapshot() async throws -> SyncSnapshot {
        try await read(request("v1/sync/snapshot"))
    }

    public func changes(cursor: UInt64) async throws -> SyncPage {
        try await read(request("v1/sync", query: [
            URLQueryItem(name: "cursor", value: String(cursor)),
            URLQueryItem(name: "limit", value: "500"),
        ]))
    }

    public func submit(_ pending: PendingSubmission) async throws -> SubmissionReceipt {
        var call = try resource(
            pending.requestId,
            pending.route,
            method: "POST",
            body: pending.body()
        )
        call.setValue(pending.key.stringValue, forHTTPHeaderField: "Idempotency-Key")
        return try await read(call)
    }

    public func draft(_ id: RequestId, revision: UInt32) async throws -> RemoteDraft {
        try await read(resource(id, "drafts", query: [
            URLQueryItem(name: "baseRevision", value: String(revision)),
        ]))
    }

    public func putDraft(
        _ draft: DraftDocument,
        expectedVersion: UInt64
    ) async throws -> RemoteDraft {
        guard draft.accountId == account?.accountId else { throw InboxError.wrongAccount }
        struct Update: Encodable {
            let baseRevision: UInt32
            let expectedVersion: UInt64
            let draft: DraftDocument
        }
        let update = Update(baseRevision: draft.baseRevision, expectedVersion: expectedVersion,
                            draft: draft.synced)
        return try await read(resource(draft.requestId, "drafts", method: "PUT",
                                       body: JSONEncoder().encode(update)))
    }

    public func deleteDraft(_ id: RequestId, revision: UInt32, branchId: String) async throws {
        let call = try resource(id, "drafts", method: "DELETE", query: [
            URLQueryItem(name: "baseRevision", value: String(revision)),
            URLQueryItem(name: "branchId", value: branchId),
        ])
        _ = try await send(call, accepting: [200, 204])
    }
}

extension HTTPInboxTransport {
    func stream(
        _ digest: ContentDigest,
        from start: UInt64?,
        limit: UInt64,
        progress: @escaping @Sendable (Int64) -> Void,
        write: @escaping @Sendable (Data) throws -> Void
    ) async throws -> (written: UInt64, declared: UInt64?) {
        var call = try request("v1/blobs/\(digest.stringValue.suffix(64))")
        call.setValue(start.map { "bytes=\($0)-" }, forHTTPHeaderField: "Range")
        let origin = destination
        let receiver = BlobReceiver(write: write, progress: progress)
        let task = session.dataTask(with: call)
        task.delegate = receiver
        return try await withTaskCancellationHandler {
            let response = try await receiver.response(from: task)
            do {
                let declared = try verified(response, for: call, sentTo: origin)
                    .servedLength(from: start)
                guard declared.map({ $0 <= limit }) ?? true else { throw InboxError.invalidMedia }
                receiver.decide(limit)
                return try await (receiver.finished(), declared)
            } catch {
                receiver.decide(nil)
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }
}

public extension HTTPInboxTransport {
    nonisolated var tokenHash: String? {
        token.map { SHA256.hash(data: Data($0.utf8)).hex }
    }
}
