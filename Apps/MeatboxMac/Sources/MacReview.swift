import CryptoKit
import Foundation
import MeatboxCore
import Observation

@MainActor @Observable
final class MacReview {
    private struct Inputs {
        var document: DraftDocument
        var selections: MacSelections
    }

    private struct Sidecar: Codable {
        var selections: MacSelections
    }

    private struct Correction {
        var inputs: Inputs
        var eventId: EventId
        let session: DraftSession
    }

    let replyFiles = ReplyFileState()
    let permission = PermissionReviewState()
    var disposition: Disposition?
    let store: InboxStore
    let id: RequestId
    let revision: UInt32
    private let snapshot: DecisionRequest
    private let file: URL?
    private let drafts: DraftFileStore
    private let referenceToken = UUID()
    let session: DraftSession?
    private var local: Inputs
    private var correction: Correction? {
        didSet {
            let old = Set(oldValue?.inputs.document.replyAttachments.map(\.digest) ?? [])
            let new = Set(correction?.inputs.document.replyAttachments.map(\.digest) ?? [])
            drafts.setReplyFileReferences(new, for: id, token: referenceToken)
            let removed = old.subtracting(new)
            if !removed.isEmpty {
                Task { [store, id] in await store.engine.pruneReplyFiles(removed, for: id) }
            }
        }
    }

    private(set) var conflicts: [DraftBranch] = []
    @ObservationIgnored var viewport = DraftViewport()
    private(set) var previous: DraftDocument?
    private(set) var previousInputs: [String] = []
    var busy = false
    var problem: String?
    var primary: AnswerPayload?
    var choiceOrder: [String] = []

    var request: DecisionRequest {
        guard let current = store.cache.requests[id], current.revision.revision == revision else {
            return snapshot
        }
        return current
    }

    func matches(_ request: DecisionRequest, in store: InboxStore?) -> Bool {
        self.store === store && id == request.identity.requestId
            && revision == request.revision.revision
    }

    private var active: Correction? {
        guard let correction, store.cache.keepsCorrection(of: id, from: correction.eventId)
        else { return nil }
        return correction
    }

    private func recorded(_ record: AnswerRecord) throws -> Inputs {
        var document = DraftDocument(request: request, updatedAt: record.answeredAt)
        document.seed(record.submission.answer, for: request)
        let selections = try MacSelections(correcting: record.submission.answer)
        return Inputs(document: document, selections: selections)
    }

    var document: DraftDocument {
        (active?.inputs ?? local).document
    }

    var selections: MacSelections {
        (active?.inputs ?? local).selections
    }

    var correcting: Bool {
        active != nil
    }

    var studySession: DraftSession? {
        active?.session ?? session
    }

    var base: EventId? {
        active?.eventId
    }

    var replaced: [String]? {
        active.flatMap { request.replacedAnswer(since: $0.eventId) }
    }

    init(request: DecisionRequest, store: InboxStore, directory: URL?) throws {
        snapshot = request
        self.store = store
        drafts = store.engine.drafts
        let revision = request.revision.revision
        let id = request.identity.requestId
        self.id = id
        self.revision = revision
        let file = Self.file(id, revision: revision, in: directory)
        self.file = file
        session = switch request.interaction {
        case .rank, .rate, .buildCheck:
            try DraftSession(request: request, store: store.engine.drafts,
                             sync: store.engine.draftSync)
        default: nil
        }
        let saved = try Self.sidecar(at: file)
        local = Inputs(
            document: DraftDocument(request: request, updatedAt: request.revision.updatedAt),
            selections: saved?.selections ?? MacSelections()
        )
        let prior = revision > 1
            ? (try? Self.sidecar(at: Self.file(id, revision: revision - 1, in: directory))) : nil
        previousInputs = prior?.selections.summary ?? []
        if revision > 1 {
            previous = try? store.engine.drafts.load(id, revision: revision - 1)?.draft
        }
        try reload()
    }

    deinit {
        drafts.setReplyFileReferences([], for: id, token: referenceToken)
    }

    private static func file(_ id: RequestId, revision: UInt32, in directory: URL?) -> URL? {
        let key = "\(id.stringValue):\(revision)"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appending(component: "review-\(hash).json")
    }

    private static func sidecar(at file: URL?) throws -> Sidecar? {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(Sidecar.self, from: Data(contentsOf: file))
    }

    func reload() throws {
        if correction != nil, active == nil {
            correction = nil
        }
        if let record = try store.engine.drafts.load(id, revision: revision) {
            if local.document != record.draft {
                local.document = record.draft
            }
            viewport = record.viewport
            if conflicts != record.conflictBranches {
                conflicts = record.conflictBranches
            }
        }
        session?.reload()
    }

    func mutate(from surface: UUID, _ change: (inout DraftDocument) -> Void) throws {
        if var active {
            change(&active.inputs.document)
            correction = active
            return
        }
        let now = try Timestamp(Date.now.ISO8601Format(.init(includingFractionalSeconds: true)))
        local.document = try store.edit(local.document, viewport: viewport, surface: surface) {
            let before = $0
            change(&$0)
            if $0 != before {
                $0.updatedAt = now
            }
        }
    }

    func correct() throws {
        guard case let .answered(record) = request.outcome else { return }
        primary = nil
        if case let .buildCheck(value) = record.submission.answer {
            disposition = value.disposition
        } else {
            disposition = nil
        }
        replyFiles.cancelImports()
        correction = try Correction(inputs: recorded(record), eventId: record.eventId,
                                    session: DraftSession(correcting: request))
    }

    func replaceLatest() {
        guard correcting, let record = request.recordedAnswer else { return }
        correction?.eventId = record.eventId
    }

    func cancelCorrection() {
        guard !busy else { return }
        primary = nil
        disposition = nil
        correction = nil
        replyFiles.cancelImports()
    }

    func save(_ next: MacSelections) throws {
        if var active {
            active.inputs.selections = next
            correction = active
            return
        }
        if let file {
            try JSONEncoder().encode(Sidecar(selections: next))
                .write(to: file, options: .atomic)
        }
        local.selections = next
    }
}
