import CryptoKit
import Foundation

private struct UploadInit: Encodable {
    let digest: ContentDigest
    let byteSize: Int
    let mediaType: String
}

private struct UploadTicket: Decodable {
    let uploadId: String
    let offset: Int?
}

private struct UploadReceipt: Decodable {
    let attachmentId: AttachmentId
}

public extension HTTPInboxTransport {
    func uploadScreenshot(
        _ digest: ContentDigest,
        from store: DraftFileStore,
        credentials: any CredentialStore
    ) async throws -> AttachmentId {
        guard account?.directory == store.account.directory else { throw InboxError.wrongAccount }
        let bytes = try store.screenshot(digest)
        let metadata = UploadInit(digest: digest, byteSize: bytes.count, mediaType: "image/png")
        let url = endpoint.appending(path: "v1/uploads")
        let response = try await uploadRequest(url.appending(component: "init"), method: "POST",
                                               body: JSONEncoder().encode(metadata),
                                               credentials: credentials)
        let ticket = try JSONDecoder().decode(UploadTicket.self, from: response)
        let offset = ticket.offset ?? 0
        guard ticket.uploadId.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil,
              (0 ..< bytes.count).contains(offset) else { throw URLError(.badServerResponse) }
        let range = offset == 0 ? nil : "bytes \(offset)-\(bytes.count - 1)/\(bytes.count)"
        let receipt = try await uploadRequest(url.appending(component: ticket.uploadId),
                                              method: "PUT", body: bytes.dropFirst(offset),
                                              range: range, credentials: credentials)
        return try JSONDecoder().decode(UploadReceipt.self, from: receipt).attachmentId
    }

    private func uploadRequest(
        _ url: URL,
        method: String,
        body: Data,
        range: String? = nil,
        credentials: any CredentialStore
    ) async throws -> Data {
        guard let account,
              let token = try account.access({ try credentials.token(for: account.accountId) }),
              SHA256.hash(data: Data(token.utf8)).hex == tokenHash
        else { throw URLError(.userAuthenticationRequired) }
        var call = URLRequest(url: url)
        call.httpMethod = method
        call.httpBody = body
        call.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        call.setValue("1", forHTTPHeaderField: "X-Meatbox-Schema-Version")
        call.setValue(method == "POST" ? "application/json" : "application/octet-stream",
                      forHTTPHeaderField: "Content-Type")
        call.setValue(range, forHTTPHeaderField: "Content-Range")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: call, delegate: TransferDelegate())
        try Task.checkCancellation()
        try account.access {}
        guard let http = response as? HTTPURLResponse,
              http.value(forHTTPHeaderField: "X-Meatbox-Account-Id") == account.accountId
              .stringValue
        else { throw InboxError.wrongAccount }
        guard (200 ... 299).contains(http.statusCode)
        else { throw InboxError.rejected(http.statusCode, "upload") }
        return data
    }

    func resumeDownload(
        _ media: PresentMedia,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> URL {
        guard let account else { throw InboxError.wrongAccount }
        let folder = account.directory.appending(path: "partial")
        let partial = folder.appending(component: String(media.digest.stringValue.suffix(64)))
        let file = try account.access {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: partial.path) {
                try Data().write(to: partial, options: .withoutOverwriting)
            }
            return try FileHandle(forWritingTo: partial)
        }
        defer { try? file.close() }
        let offset = try file.seekToEnd()
        guard offset <= media.byteSize.value else { throw InboxError.invalidMedia }
        var position = offset
        while position < media.byteSize.value {
            let start = position
            let end = min(media.byteSize.value, start + 4 * 1024 * 1024)
            let range = start ... end - 1
            let rest = try await download(media.digest, range: range) {
                progress(Int64(start) + $0)
            }
            defer { try? FileManager.default.removeItem(at: rest) }
            let input = try FileHandle(forReadingFrom: rest)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty {
                try Task.checkCancellation()
                try account.access { try file.write(contentsOf: chunk) }
                position += UInt64(chunk.count)
            }
        }
        do {
            try AttachmentStore.verify(partial, media: media)
        } catch InboxError.invalidMedia {
            try file.truncate(atOffset: 0)
            throw InboxError.invalidMedia
        }
        try account.access {}
        return partial
    }
}
