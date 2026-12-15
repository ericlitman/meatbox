import Foundation
import Observation

@MainActor @Observable
public final class DraftSession {
    public private(set) var document: DraftDocument
    public private(set) var status: String?
    @ObservationIgnored private var saved: DraftDocument
    @ObservationIgnored private var pending: [(inout DraftDocument) -> Void] = []
    private let store: DraftFileStore?
    private let sync: DraftSyncCoordinator?

    public init(
        request: DecisionRequest,
        store: DraftFileStore,
        sync: DraftSyncCoordinator?
    ) throws {
        guard request.authority.recipientId == store.account.accountId else {
            throw InboxError.wrongAccount
        }
        let loaded = try store.load(request.identity.requestId, revision: request.revision.revision)
        let document = try loaded?.draft
            ?? DraftDocument(request: request, updatedAt: Timestamp.instant(Date()))
        self.document = document
        saved = document
        self.store = store
        self.sync = sync
    }

    public init(correcting request: DecisionRequest) throws {
        guard case let .answered(record) = request.outcome else {
            throw InboxError.invalidAction("not correctable")
        }
        var document = DraftDocument(request: request, updatedAt: record.answeredAt)
        document.seed(record.submission.answer, for: request)
        self.document = document
        saved = document
        store = nil
        sync = nil
    }

    public func update(_ change: @escaping (inout DraftDocument) -> Void) {
        var next = document
        change(&next)
        guard next.matches(document) else {
            status = "Couldn’t save progress."
            return
        }
        document = next
        pending.append(change)
        save()
    }

    public func check(
        _ spec: BuildCheckSpec, _ edit: @escaping (inout DeviceCheckEngine) -> Void
    ) {
        update { document in
            var engine = DeviceCheckEngine(spec: spec, document: document)
            edit(&engine)
            document = engine.document
        }
    }

    public func savePending() -> Bool {
        if !pending.isEmpty {
            save()
        }
        return pending.isEmpty
    }

    public func flush() async {
        guard savePending() else { return }
        do {
            try await sync?.sync(document.requestId, revision: document.baseRevision)
            if pending.isEmpty {
                status = nil
            }
        } catch {
            if pending.isEmpty {
                status = "Saved on this device. Sync unavailable."
            }
        }
        reload()
    }

    public func reload() {
        guard let record = try? store?.load(document.requestId, revision: document.baseRevision)
        else { return }
        saved = record.draft
        var latest = record.draft
        for change in pending {
            change(&latest)
        }
        document = latest
    }

    private func save() {
        do {
            let stamp = try Timestamp.instant(Date())
            let changes = pending
            let apply = { (draft: inout DraftDocument) in
                for change in changes {
                    change(&draft)
                }
                draft.updatedAt = stamp
            }
            if let store {
                saved = try store.edit(saved, change: apply).draft
            } else {
                apply(&saved)
            }
            pending.removeAll()
            document = saved
            status = nil
        } catch {
            status = "Couldn’t save progress."
        }
    }
}
