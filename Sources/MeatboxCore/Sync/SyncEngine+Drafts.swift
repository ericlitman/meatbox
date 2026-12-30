import Foundation

extension SyncEngine {
    func uploadDrafts(replayed: Set<RequestId>) async throws {
        guard let draftSync else { return }
        for (id, request) in cache.requests {
            try Task.checkCancellation()
            do {
                let revision = request.revision.revision
                if replayed.contains(id) || request.revision.state != .open {
                    try await draftSync.sync(id, revision: revision)
                } else {
                    try await draftSync.syncIfSettled(id, revision: revision)
                }
            } catch let error as CancellationError {
                throw error
            } catch let error as SharedFileLockError {
                throw error
            } catch {
                try Task.checkCancellation()
            }
        }
    }

    func restage(_ pending: PendingSubmission) async throws {
        guard let uploads = transport as? any ScreenshotTransport,
              let project = cache.requests[pending.requestId]?.identity.projectId else { return }
        for digest in pending.screenshots where (try? drafts.screenshot(digest)) != nil {
            do {
                _ = try await uploads.uploadScreenshot(digest, project: project, from: drafts)
            } catch {
                switch error {
                case InboxError.rejected(408, _), InboxError.rejected(429, _),
                     InboxError.rejected(500..., _):
                    throw error
                case let failure as URLError where ![.badServerResponse, .badURL]
                    .contains(failure.code):
                    throw error
                default: break
                }
            }
        }
    }
}
