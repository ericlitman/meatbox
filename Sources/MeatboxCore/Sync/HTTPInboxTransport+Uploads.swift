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

    func download(
        _ digest: ContentDigest,
        range: PartialRangeFrom<UInt64>? = nil,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil)
        else { throw CocoaError(.fileWriteUnknown) }
        do {
            let output = try FileHandle(forWritingTo: file)
            defer { try? output.close() }
            let (written, declared) = try await stream(
                digest, from: range?.lowerBound, limit: .max, progress: progress
            ) { try output.write(contentsOf: $0) }
            guard declared.map({ $0 == written }) ?? true
            else { throw InboxError.rejected(206, "blob") }
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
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
        var position = try file.seekToEnd()
        if position > media.byteSize.value {
            try account.access { try file.truncate(atOffset: 0) }
            position = 0
        }
        while position < media.byteSize.value {
            let start = position
            let (written, _) = try await stream(
                media.digest,
                from: start == 0 ? nil : start,
                limit: media.byteSize.value - start,
                progress: { progress(Int64(start) + $0) },
                write: { chunk in try account.access { try file.write(contentsOf: chunk) } }
            )
            guard written > 0 else { throw InboxError.invalidMedia }
            position += written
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
