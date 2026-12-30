import Foundation
@testable import MeatboxCore
import Testing

extension NotificationTapSyncTests {
    func checkExtensionCommit(cold: Bool, state: RequestState) async throws {
        let bytes = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk" +
                "+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let request = try imageRequest(bytes: bytes, size: bytes.count)
        let harness = try ControllerHarness([request])
        try await harness.store.refresh()
        let app = harness.store.engine.drafts.account
        let root = app.directory.deletingLastPathComponent().deletingLastPathComponent()
        let service = AccountDirectory(root: root, accountId: app.accountId)
        let engine = try SyncEngine(account: service, transport: harness.server,
                                    settleOutgoing: false)
        let row = try #require(harness.store.projection[.toAnswer].first)
        let input = InboxSummaryInput(row, request: request)
        let initial = InboxRowSummaries.text(for: row, request: request)
        #expect(initial == input.fallback)
        await harness.server.publish(request.updating(state), seq: 2)
        try await engine.pullOnly()
        let media = try #require(row.thumbnailMedia(in: request))
        try cacheImage(bytes, at: service.blob(media.digest))
        let (controller, store) = try tapTarget(harness, root: root, cold: cold)
        let event = NotificationEvent(request: request, eventSeq: 2)
        let expected: NotificationRoute = state == .open
            ? .review(row.id, revision: event.revision)
            : .receipt(row.id, revision: event.revision, state: state)
        await harness.server.holdNextChanges()
        await controller.tapped(event)
        #expect(controller.consumeRoute() == expected)
        try await harness.server.waitForChangeCall(3)
        #expect(store.refreshing)
        if state == .open {
            #expect(InboxRowSummaries.text(for: row, request: request) == input.fallback)
        }
        let files = AttachmentStore(fixturesAt: root.appending(path: "absent.json"), account: app)
        let cached = try await files.file(for: media)
        #expect(cached == service.blob(media.digest))
        _ = try VerifiedImage.decode(cached, media: media, maxPixelSize: 156)
        await harness.server.release()
        try await waitUntil("the refresh to finish") { !store.refreshing }
    }

    private func cacheImage(_ bytes: Data, at blob: URL) throws {
        try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: blob)
    }

    private func tapTarget(
        _ harness: ControllerHarness, root: URL, cold: Bool
    ) throws -> (NotificationController, InboxStore) {
        guard cold else { return (harness.controller, harness.store) }
        let reopened = AccountDirectory(
            root: root,
            accountId: harness.request.authority.recipientId
        )
        let store = try InboxStore(engine: SyncEngine(account: reopened, transport: harness.server))
        let controller = try NotificationController(
            transport: harness.server, center: harness.center, deviceId: DeviceId("test"),
            platform: .ios, environment: .sandbox, foreground: { true },
            preferences: harness.defaults, store: store
        )
        return (controller, store)
    }
}
