import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

@Test func removedReplyFilesArePrunedWithTheirPreviews() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let sources = ["notes.txt", "gone.txt"].map { root.appending(component: $0) }
    for source in sources {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(source.lastPathComponent.utf8).write(to: source)
    }
    let (kept, keptHold) = try store.importReplyFile(sources[0], for: id)
    let (gone, goneHold) = try store.importReplyFile(sources[1], for: id)
    store.pruneReplyFiles(for: id, keeping: [])
    #expect(try store.replyFile(gone, for: id).lastPathComponent == String(gone.digest
            .stringValue.suffix(64)))
    store.releaseReplyFile(keptHold)
    store.releaseReplyFile(goneHold)
    let preview = try store.replyPreview(kept, for: id)
    #expect(preview.lastPathComponent == "notes.txt")
    #expect(try Data(contentsOf: preview) == Data("notes.txt".utf8))
    try store.releaseReplyFile(store.importReplyFile(sources[0], for: id).hold)
    let inode = { (url: URL) in
        try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
    }
    #expect(try inode(store.replyPreview(kept, for: id)) == inode(store.replyFile(kept, for: id)))
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.replyAttachments = [kept]
    try store.edit(draft)
    store.pruneReplyFiles(for: id, keeping: [])
    #expect(throws: (any Error).self) { try store.replyFile(gone, for: id) }
    #expect(try store.replyFile(kept, for: id).lastPathComponent == String(kept.digest
            .stringValue.suffix(64)))
    #expect(FileManager.default.fileExists(atPath: preview.path))
    draft.replyAttachments = []
    try store.edit(draft)
    store.pruneReplyFiles(for: id, keeping: [])
    #expect(throws: (any Error).self) { try store.replyFile(kept, for: id) }
    #expect(!FileManager.default.fileExists(atPath: preview.path))
}

@Test func longReplyFilenameExportsWithinTheComponentLimit() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let digest = try ContentDigest("sha256:" + SHA256.hash(data: Data("blob".utf8)).hex)
    let file = ReplyAttachment(
        digest: digest,
        filename: String(repeating: "a", count: 300) + ".txt",
        mediaType: "text/plain",
        byteSize: 4
    )
    #expect(file.isValid)
    let server = try StubServer(responding: """
    HTTP/1.1 200 OK\r
    Content-Length: 4\r
    X-Meatbox-Account-Id: synthetic\r
    \r
    blob
    """)
    let transport = try await pairedTransport(server.start(), root: root,
                                              credentials: InMemoryCredentialStore())
    let export = try await AttachmentStore(transport: transport, byteLimit: 1024)
        .typedFile(for: file)
    #expect(export.lastPathComponent == String(repeating: "a", count: 200) + ".txt")
    #expect(try String(contentsOf: export, encoding: .utf8) == "blob")
}
