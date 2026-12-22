import CryptoKit
import Foundation
@testable import MeatboxCore
import Observation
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
    let both: Set = [kept.digest, gone.digest]
    store.pruneReplyFiles(both, for: id, keeping: [])
    #expect(try store.replyFile(gone, for: id).lastPathComponent == String(gone.digest
            .stringValue.suffix(64)))
    store.setReplyFileReferences([], for: id, token: keptHold)
    store.setReplyFileReferences([], for: id, token: goneHold)
    let preview = try store.replyPreview(kept, for: id)
    #expect(preview.lastPathComponent == "notes.txt")
    #expect(try Data(contentsOf: preview) == Data("notes.txt".utf8))
    try store.setReplyFileReferences(
        [],
        for: id,
        token: store.importReplyFile(sources[0], for: id).hold
    )
    let inode = { (url: URL) in
        try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
    }
    #expect(try inode(store.replyPreview(kept, for: id)) == inode(store.replyFile(kept, for: id)))
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.replyAttachments = [kept]
    try store.edit(draft)
    store.pruneReplyFiles(both, for: id, keeping: [])
    #expect(throws: (any Error).self) { try store.replyFile(gone, for: id) }
    #expect(try store.replyFile(kept, for: id).lastPathComponent == String(kept.digest
            .stringValue.suffix(64)))
    #expect(FileManager.default.fileExists(atPath: preview.path))
    draft.replyAttachments = []
    try store.edit(draft)
    store.pruneReplyFiles([kept.digest], for: id, keeping: [])
    #expect(throws: (any Error).self) { try store.replyFile(kept, for: id) }
    #expect(!FileManager.default.fileExists(atPath: preview.path))
}

@Test func prunedReplyFilesStayWhileReferencedAndSpareOthers() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files = try ["first.txt", "second.txt"].map { name in
        let source = root.appending(component: name)
        try Data(name.utf8).write(to: source)
        let (file, hold) = try store.importReplyFile(source, for: id)
        store.setReplyFileReferences([], for: id, token: hold)
        return file
    }
    let token = UUID()
    store.setReplyFileReferences([files[0].digest], for: id, token: token)
    store.pruneReplyFiles([files[0].digest], for: id, keeping: [])
    #expect(throws: Never.self) { try store.replyFile(files[0], for: id) }
    let other = try mixedRequests()[1].identity.requestId
    let (copy, hold) = try store.importReplyFile(root.appending(component: "first.txt"), for: other)
    store.setReplyFileReferences([], for: other, token: hold)
    store.pruneReplyFiles([copy.digest], for: other, keeping: [])
    #expect(throws: (any Error).self) { try store.replyFile(copy, for: other) }
    #expect(throws: Never.self) { try store.replyFile(files[0], for: id) }
    store.setReplyFileReferences([], for: id, token: token)
    store.pruneReplyFiles([files[0].digest], for: id, keeping: [])
    #expect(throws: (any Error).self) { try store.replyFile(files[0], for: id) }
    #expect(throws: Never.self) { try store.replyFile(files[1], for: id) }
}

@Test func answeredReplyFilesLeaveTheDraftForTheCache() async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let revision = request.revision.revision
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let engine = try SyncEngine(account: account,
                                transport: ReplayTransport(snapshot([request]), drops: 0))
    try await engine.synchronize()
    let store = engine.drafts
    let source = root.appending(component: "notes.txt")
    try Data("notes".utf8).write(to: source)
    let (file, hold) = try store.importReplyFile(source, for: id)
    store.setReplyFileReferences([], for: id, token: hold)
    let unsent = root.appending(component: "unsent.txt")
    try Data("unsent".utf8).write(to: unsent)
    let (kept, keptHold) = try store.importReplyFile(unsent, for: id)
    store.setReplyFileReferences([], for: id, token: keptHold)
    #expect(try store.localState(id, revision: revision) == .none)
    let blank = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    let record = try store.edit(blank) { $0.replyAttachments = [file, kept] }
    #expect(!record.unsynced)
    #expect(try store.localState(id, revision: revision) == .attachmentsOnly)
    #expect(try store.localState(id, revision: revision + 1) == .attachmentsOnly)
    let preview = try store.replyPreview(file, for: id)
    try await InboxActionController(engine: engine)
        .answer(.respond("text", attachments: [file]), for: request)
    try await engine.synchronize()
    #expect(try store.load(id, revision: revision)?.draft.replyAttachments == [kept])
    #expect(try store.localState(id, revision: revision) == .attachmentsOnly)
    try store.clearReplyAttachments(id, revision: revision, removing: [kept.digest])
    #expect(try store.load(id, revision: revision)?.draft.replyAttachments == [])
    #expect(try store.localState(id, revision: revision) == .none)
    #expect(!FileManager.default.fileExists(atPath: preview.deletingLastPathComponent().path))
    #expect(throws: (any Error).self) { try store.replyPreview(file, for: id) }
    #expect(try store.replyFile(file, for: id) == account.blob(file.digest))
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

@MainActor @Test(arguments: [true, false])
func replyFileNoticeTracksTextUpload(reject: Bool) async throws {
    let request = try mixedRequests()[1]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let server = DraftServer([request])
    let clock = DraftClock()
    let engine = try SyncEngine(account: account, transport: server, draftUploadDelay: .seconds(1),
                                sleep: clock.sleep)
    let inbox = InboxStore(engine: engine)
    try await inbox.refresh()
    let file = try ReplyAttachment(digest: request.revision.contentDigest, filename: "note.txt",
                                   mediaType: "text/plain", byteSize: 1)
    let surface = UUID()
    inbox.editHere(id, surface: surface)
    let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try inbox.edit(draft, viewport: DraftViewport(), surface: surface) {
        $0.replyAttachments = [file]
    }
    #expect(inbox.draftNotice(for: id)?.label == "Not sent yet")
    #expect(inbox.projection.rows.first?.draftNotice == .attachmentsOnly)
    await engine.draftSync?.flushAllPending()
    #expect(await server.puts.isEmpty)
    if reject {
        await server.rejectNext(id)
    }
    let release = await server.pauseNext()
    try inbox.edit(draft, viewport: DraftViewport(), surface: surface) { $0.generalNote = "new" }
    #expect(inbox.draftNotice(for: id) == nil)
    try await clock.timer().finish()
    let sent = try await server.started.stream.nextValue()
    #expect(sent.generalNote == "new" && sent.synced.replyAttachments.isEmpty)
    #expect(inbox.draftNotice(for: id) == nil)
    let changed = AsyncStream<Void>.makeStream()
    withObservationTracking {
        _ = inbox.draftNotices
    } onChange: {
        changed.continuation.yield()
    }
    release.finish()
    try await changed.stream.nextValue()
    if reject {
        #expect(inbox.draftNotice(for: id)?.label == "Draft on this device")
        #expect(inbox.freshness == .live && inbox.failure == nil)
        try await inbox.refresh()
    }
    #expect(inbox.draftNotice(for: id) == .attachmentsOnly)
    #expect(inbox.draftRevisions[id] == 1)
    #expect(await server.puts.count == (reject ? 2 : 1))
}
