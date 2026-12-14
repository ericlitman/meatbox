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
        from store: DraftFileStore
    ) async throws -> AttachmentId {
        guard account?.directory == store.account.directory else { throw InboxError.wrongAccount }
        let bytes = try store.screenshot(digest)
        let accepted = Set(200 ... 299)
        let metadata = UploadInit(digest: digest, byteSize: bytes.count, mediaType: "image/png")
        let start = try request("v1/uploads/init", method: "POST",
                                body: JSONEncoder().encode(metadata))
        let reply = try await send(start, accepting: accepted).0
        let ticket = try JSONDecoder().decode(UploadTicket.self, from: reply)
        let offset = ticket.offset ?? 0
        guard ticket.uploadId.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil,
              (0 ..< bytes.count).contains(offset) else { throw URLError(.badServerResponse) }
        var upload = try request("v1/uploads/\(ticket.uploadId)", method: "PUT",
                                 body: bytes.dropFirst(offset))
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if offset > 0 {
            upload.setValue("bytes \(offset)-\(bytes.count - 1)/\(bytes.count)",
                            forHTTPHeaderField: "Content-Range")
        }
        let receipt = try await send(upload, accepting: accepted).0
        return try JSONDecoder().decode(UploadReceipt.self, from: receipt).attachmentId
    }
}
