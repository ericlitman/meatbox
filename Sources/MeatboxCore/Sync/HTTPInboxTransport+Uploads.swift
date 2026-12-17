import CryptoKit
import Foundation

private struct UploadInit: Encodable {
    struct File: Encodable {
        let digest: ContentDigest
        let byteSize: Int64
        let mediaType: String
    }

    let operationKind: String
    let project: ProjectId
    let files: [File]
}

private struct UploadPlan: Decodable {
    struct Entry: Decodable {
        let digest: ContentDigest
        let status: String
        let uploadId: String?
    }

    let resolvedProjectId: ProjectId
    let uploads: [Entry]
}

public protocol ScreenshotTransport: Sendable {
    func uploadScreenshot(
        _ digest: ContentDigest,
        project: ProjectId,
        from store: DraftFileStore
    ) async throws -> AttachmentId
}

extension HTTPInboxTransport: ScreenshotTransport {}

public extension HTTPInboxTransport {
    func submittedScreenshot(_ digest: ContentDigest) async throws -> Data {
        let file = try await download(digest)
        defer { try? FileManager.default.removeItem(at: file) }
        let bytes = try Data(contentsOf: file)
        guard "sha256:" + SHA256.hash(data: bytes).hex == digest.stringValue else {
            throw InboxError.invalidMedia
        }
        return bytes
    }

    func uploadScreenshot(
        _ digest: ContentDigest,
        project: ProjectId,
        from store: DraftFileStore
    ) async throws -> AttachmentId {
        guard account?.directory == store.account.directory else { throw InboxError.wrongAccount }
        let bytes = try store.screenshot(digest)
        let file = UploadInit.File(digest: digest, byteSize: Int64(bytes.count),
                                   mediaType: "image/png")
        if var upload = try await prepare(file, project: project, kind: "buildCheck") {
            upload.httpBody = bytes
            _ = try await send(upload, accepting: [204])
        }
        return try AttachmentId(digest.stringValue)
    }

    internal func uploadReply(
        _ file: ReplyAttachment, requestId: RequestId, project: ProjectId,
        from store: DraftFileStore
    ) async throws {
        guard account?.directory == store.account.directory else { throw InboxError.wrongAccount }
        let spec = UploadInit.File(digest: file.digest, byteSize: file.byteSize,
                                   mediaType: file.mediaType)
        guard let upload = try await prepare(spec, project: project, kind: "replyAttachment")
        else { return }
        guard let url = try? store.replyFile(file, for: requestId) else {
            try Task.checkCancellation()
            throw InboxError.rejected(422, "missing_blob")
        }
        _ = try await send(upload, accepting: [204], file: url)
    }

    private func prepare(
        _ file: UploadInit.File, project: ProjectId, kind: String
    ) async throws -> URLRequest? {
        let input = UploadInit(operationKind: kind, project: project, files: [file])
        let start = try await request("v1/uploads/init", method: "POST",
                                      body: JSONEncoder().encode(input))
        let reply = try await send(start).0
        let plan = try JSONDecoder().decode(UploadPlan.self, from: reply)
        guard plan.resolvedProjectId == project, plan.uploads.count == 1,
              let entry = plan.uploads.first, entry.digest == file.digest
        else { throw URLError(.badServerResponse) }
        switch (entry.status, entry.uploadId) {
        case ("alreadyPresent", nil):
            return nil
        case let ("uploadRequired", id?) where id.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil:
            var upload = try await request("v1/uploads/\(id)", method: "PUT")
            upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            return upload
        default:
            throw URLError(.badServerResponse)
        }
    }
}
