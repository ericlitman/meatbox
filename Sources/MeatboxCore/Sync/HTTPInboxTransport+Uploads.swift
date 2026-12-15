import CryptoKit
import Foundation

private struct UploadInit: Encodable {
    struct File: Encodable {
        let digest: ContentDigest
        let byteSize: Int
        let mediaType: String
    }

    let operationKind = "buildCheck"
    let project: ProjectId
    let files: [File]
}

private struct UploadPlan: Decodable {
    struct Entry: Decodable {
        let digest: ContentDigest
        let status: String
        let uploadId: String?
    }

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
        let file = UploadInit.File(digest: digest, byteSize: bytes.count, mediaType: "image/png")
        let start = try request("v1/uploads/init", method: "POST",
                                body: JSONEncoder().encode(UploadInit(project: project,
                                                                      files: [file])))
        let reply = try await send(start).0
        let plan = try JSONDecoder().decode(UploadPlan.self, from: reply)
        guard plan.uploads.count == 1, let entry = plan.uploads.first, entry.digest == digest
        else { throw URLError(.badServerResponse) }
        switch (entry.status, entry.uploadId) {
        case ("alreadyPresent", nil):
            break
        case let ("uploadRequired", id?) where id.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil:
            var upload = try request("v1/uploads/\(id)", method: "PUT", body: bytes)
            upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            _ = try await send(upload, accepting: [204])
        default:
            throw URLError(.badServerResponse)
        }
        return try AttachmentId(digest.stringValue)
    }
}
