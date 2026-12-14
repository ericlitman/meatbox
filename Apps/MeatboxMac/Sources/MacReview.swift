import CryptoKit
import MeatboxCore
import SwiftUI

@MainActor @Observable
final class MacReview {
    let request: DecisionRequest
    let store: InboxStore
    private let file: URL?
    private(set) var document: DraftDocument
    private(set) var selections = MacSelections()
    private(set) var conflicts: [DraftBranch] = []
    private var viewport = DraftViewport()
    private(set) var previous: DraftDocument?
    var busy = false
    var problem: String?
    var correcting = false

    var id: RequestId {
        request.identity.requestId
    }

    init(request: DecisionRequest, store: InboxStore, directory: URL?) throws {
        self.request = request
        self.store = store
        let key = "\(request.identity.requestId.stringValue):\(request.revision.revision)"
            + request.revision.contentDigest.stringValue
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        file = directory?.appending(component: "mac-\(hash).json")
        document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        if let file, FileManager.default.fileExists(atPath: file.path) {
            selections = try JSONDecoder().decode(MacSelections.self, from: Data(contentsOf: file))
        }
        let revision = request.revision.revision
        if revision > 1 {
            previous = try store.engine.drafts.load(id, revision: revision - 1)?.draft
        }
        try reload()
    }

    func reload() throws {
        if let record = try store.engine.drafts.load(id, revision: request.revision.revision) {
            document = record.draft
            viewport = record.viewport
            conflicts = record.conflictBranches
        }
    }

    func save(_ draft: DraftDocument, from surface: UUID) throws {
        var next = draft
        let now = Date.now.ISO8601Format(.init(includingFractionalSeconds: true))
        next.updatedAt = try Timestamp(now)
        try store.edit(next, viewport: viewport, surface: surface)
        document = next
    }

    func save(_ next: MacSelections) throws {
        if let file {
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
        }
        selections = next
    }
}

@MainActor
struct MacEditor {
    let review: MacReview
    let surface: MacSurface
    var request: DecisionRequest {
        review.request
    }

    var store: InboxStore {
        review.store
    }

    var id: RequestId {
        review.id
    }

    var pending: Bool {
        store.cache.journal.contains { $0.requestId == id }
    }

    var supported: Bool {
        ContractCompatibility.checkWriteSupport(request).isEmpty
            && InteractionKind(request.interaction) != .artifact
    }

    var ownsLease: Bool {
        surface.workspace.store === store && store.editOwners[id] == surface.id
            && store.cache.requests[id] == request
    }

    var writable: Bool {
        guard supported, ownsLease, !pending, !review.busy,
              request.revision.expiresAt.map({ $0.instant > Date() }) != false else { return false }
        return request.revision.state == .open ||
            (review.correcting && request.revision.state == .answered &&
                InteractionKind(request.interaction) != .permission)
    }

    var draft: Binding<DraftDocument> {
        Binding(get: { review.document }, set: { next in
            guard writable else { return }
            do {
                try review.save(next, from: surface.id)
            } catch { review.problem = error.localizedDescription }
        })
    }

    var selections: Binding<MacSelections> {
        Binding(get: { review.selections }, set: { next in
            guard writable else { return }
            do {
                try review.save(next)
            } catch { review.problem = error.localizedDescription }
        })
    }

    func perform(_ action: @escaping (InboxActionController) async throws -> Void) {
        guard ownsLease, !review.busy, supported else { return }
        review.busy = true
        review.problem = nil
        Task {
            defer {
                review.busy = false
                surface.workspace.coordinator?.updateAttention()
            }
            do {
                try await store.perform(action)
                try review.reload()
            } catch let InboxError.preflight(issues) {
                review.problem = issues.map(\.message).joined(separator: " ")
            } catch let InboxError.invalidAction(reason) {
                review.problem = reason
            } catch {
                if !pending {
                    review.problem = error.localizedDescription
                }
            }
        }
    }

    func send() {
        guard writable, InteractionKind(request.interaction) != .permission else { return }
        do {
            let answer = try review.selections.answer(for: request, draft: review.document)
            let correction = review.correcting
            perform { actions in
                if correction {
                    try await actions.correct(answer, for: request)
                } else {
                    try await actions.answer(answer, for: request)
                }
            }
        } catch let InboxError.invalidAction(reason) {
            review.problem = reason
        } catch { review.problem = error.localizedDescription }
    }
}

extension Binding {
    func or<T: Sendable>(_ fallback: T) -> Binding<T> where Value == T? {
        Binding<T>(get: { wrappedValue ?? fallback }, set: { wrappedValue = $0 })
    }
}

extension Binding where Value == String? {
    var text: Binding<String> {
        Binding<String>(get: { wrappedValue ?? "" }, set: { wrappedValue = $0.isEmpty ? nil : $0 })
    }
}
