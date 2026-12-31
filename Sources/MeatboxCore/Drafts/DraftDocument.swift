import CryptoKit
import Foundation

public struct DraftDocument: Codable, Equatable, Sendable {
    public let accountId: AccountId
    public let requestId: RequestId
    public let baseRevision: UInt32
    public var selectedChoiceId: String?
    public var items: [ItemDraft]
    public var generalNote: String?
    public var scopeExtensions: [String]
    public var askBackDraft: String?
    public var updatedAt: Timestamp

    public init(request: DecisionRequest, updatedAt: Timestamp) {
        accountId = request.authority.recipientId
        requestId = request.identity.requestId
        baseRevision = request.revision.revision
        items = []
        scopeExtensions = []
        self.updatedAt = updatedAt
    }

    public init(state: DraftState, updatedAt: Timestamp) {
        accountId = state.accountId
        requestId = state.requestId
        baseRevision = state.baseRevision
        selectedChoiceId = state.selectedChoiceId
        items = state.items
        scopeExtensions = []
        self.updatedAt = updatedAt
    }

    public func item(_ id: String, digest: ContentDigest) -> ItemDraft? {
        items.first { $0.itemId.utf8.elementsEqual(id.utf8) && !$0.isStale(against: digest) }
    }

    public mutating func upsert(_ item: ItemDraft) {
        if let index = items.firstIndex(where: {
            $0.itemId.utf8.elementsEqual(item.itemId.utf8)
                && $0.attachmentDigest == item.attachmentDigest
        }) {
            items[index] = item
        } else {
            items.append(item)
        }
    }

    func payload<T: Decodable>(_: T.Type, item id: String, digest: ContentDigest) -> T? {
        guard let text = item(id, digest: digest)?.ratingDraft else { return nil }
        return try? JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    mutating func edit(
        _ id: String,
        digest: ContentDigest,
        _ change: (inout ItemDraft.Fields) -> Void
    ) {
        let current = item(id, digest: digest)
        var fields = ItemDraft.Fields(note: current?.note, playheadMs: current?.playheadMs,
                                      ratingDraft: current?.ratingDraft)
        change(&fields)
        upsert(ItemDraft(itemId: id, attachmentDigest: digest, note: fields.note,
                         pins: current?.pins ?? [], viewport: current?.viewport,
                         playheadMs: fields.playheadMs, ratingDraft: fields.ratingDraft))
    }

    static let visualReview = "visual:review"
    static let visualReviewDigest = ContentDigest(hashing: "meatbox.visual.review.v1")

    public var visualDraft: VisualDraft? {
        payload(VisualDraft.self, item: Self.visualReview, digest: Self.visualReviewDigest)
    }

    public mutating func setVisualDraft(_ draft: VisualDraft) {
        edit(Self.visualReview, digest: Self.visualReviewDigest) { $0.encode(draft) }
    }

    mutating func removeMarks(_ sent: [ImageMark]) {
        guard var visual = visualDraft else { return }
        visual.marks.removeAll(where: sent.contains)
        setVisualDraft(visual)
    }

    static let replyNote = "reply:text"
    static let replyNoteDigest = ContentDigest(hashing: "meatbox.reply.text.v1")

    public var replyText: String? {
        get { item(Self.replyNote, digest: Self.replyNoteDigest)?.note }
        set {
            if let newValue, !newValue.isEmpty {
                edit(Self.replyNote, digest: Self.replyNoteDigest) { $0.note = newValue }
            } else {
                items.removeAll {
                    $0.itemId.utf8.elementsEqual(Self.replyNote.utf8)
                        && $0.attachmentDigest == Self.replyNoteDigest
                }
            }
        }
    }

    static let studyFeedback = "study:feedback"
    static let studyFeedbackDigest = ContentDigest(hashing: "meatbox.study.feedback.v1")

    public var studyFeedback: String {
        item(Self.studyFeedback, digest: Self.studyFeedbackDigest)?.note ?? ""
    }

    mutating func setStudyFeedback(_ text: String) {
        edit(Self.studyFeedback, digest: Self.studyFeedbackDigest) {
            $0.note = text.isEmpty ? nil : text
        }
    }

    public static let askBackAnchors = "askBack:anchors"
    public static let askBackAnchorDigest = ContentDigest(hashing: "meatbox.askback.anchors.v1")

    private static func isAskBackAnchors(_ item: ItemDraft) -> Bool {
        item.itemId.utf8.elementsEqual(askBackAnchors.utf8)
            && item.attachmentDigest == askBackAnchorDigest
    }

    public mutating func clearAskBack() {
        askBackDraft = nil
        items.removeAll(where: Self.isAskBackAnchors)
    }

    public mutating func write(_ field: WritableKeyPath<Self, String?>, _ text: String) {
        self[keyPath: field] = text.isBlank ? nil : text
    }

    public mutating func restore(_ saved: Self) {
        let kept = saved.askBackDraft?.isBlank == false ? saved : self
        let files = replyAttachments
        self = saved
        clearAskBack()
        askBackDraft = kept.askBackDraft
        items += kept.items.filter(Self.isAskBackAnchors)
        replyAttachments = files
    }

    var askBackAnchorIds: [AttachmentId] {
        get throws {
            guard let note = items.first(where: Self.isAskBackAnchors)?.note, !note.isEmpty
            else { return [] }
            return try JSONDecoder().decode([AttachmentId].self, from: Data(note.utf8))
        }
    }

    func matches(_ other: Self) -> Bool {
        accountId == other.accountId && requestId == other.requestId
            && baseRevision == other.baseRevision
    }

    var synced: Self {
        var copy = self
        copy.items = items.filter { !Self.isReplyFiles($0) }.map { $0.viewing(nil) }
        return copy
    }

    func keepingLocalState(of local: Self) -> Self {
        var copy = synced
        copy.items = copy.items.map { item in
            item.viewing(local.items.first {
                $0.itemId.utf8.elementsEqual(item.itemId.utf8)
                    && $0.attachmentDigest == item.attachmentDigest
            }?.viewport)
        } + local.items.filter(Self.isReplyFiles)
        return copy
    }
}

extension ItemDraft {
    struct Fields {
        var note: String?
        var playheadMs: MediaCount?
        var ratingDraft: String?

        mutating func encode(_ value: some Encodable) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            ratingDraft = (try? encoder.encode(value))
                .flatMap { String(bytes: $0, encoding: .utf8) } ?? ratingDraft
        }
    }

    func viewing(_ viewport: NormalizedPoint?) -> Self {
        Self(itemId: itemId, attachmentDigest: attachmentDigest, note: note,
             pins: pins, viewport: viewport, playheadMs: playheadMs, ratingDraft: ratingDraft)
    }
}

public struct RecoveredDraft: Identifiable {
    public let id: String
    public let draft: DraftDocument
    public let request: DecisionRequest?

    static func branches(of record: LocalDraftRecord?, request: DecisionRequest?) -> [Self] {
        (record?.conflictBranches ?? []).map {
            Self(id: "\($0.draft.baseRevision):\($0.branchId)", draft: $0.draft, request: request)
        }
    }
}

public extension String {
    var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct DraftBranch: Codable, Equatable, Sendable {
    public let branchId: String
    public let draft: DraftDocument
}

public struct RemoteDraft: Codable, Equatable, Sendable {
    public let draftVersion: UInt64
    public let draft: DraftDocument
    public let conflictBranches: [DraftBranch]
}

public struct DraftConflict: Decodable, Error {
    public let currentVersion: UInt64
    public let currentDraft: DraftDocument
    public let savedConflictBranchId: String?
    public let conflictBranches: [DraftBranch]
}

public struct DraftViewport: Codable, Equatable, Sendable {
    public var viewedItemId: String?
    public var scrollAnchor: String?
    public var viewedCandidateId: String?
    public var pairId: String?
    public var viewedPairIds: [String]?
    public var showingAllPairs: Bool?
    public var actualPixels: Bool?
    public var flipInPlace: Bool?
    public var inspecting: Bool?
    public var zoomScale = 1.0
    public var panOffset: NormalizedPoint?

    public init() {}

    public mutating func updateScrollAnchor(offset: Double) -> Bool {
        guard offset.isFinite else { return false }
        let next = offset > 0 ? String(offset) : nil
        guard scrollAnchor != next else { return false }
        scrollAnchor = next
        return true
    }
}

public struct LocalDraftRecord: Codable, Equatable, Sendable {
    public internal(set) var draft: DraftDocument
    public internal(set) var draftVersion: UInt64 = 0
    public internal(set) var conflictBranches: [DraftBranch] = []
    public internal(set) var unsynced = true
    public internal(set) var observedRemoteVersion: UInt64 = 0
    public internal(set) var unacknowledged: DraftDocument?
    public var viewport = DraftViewport()

    public var state: DraftState {
        DraftState(accountId: draft.accountId, requestId: draft.requestId,
                   baseRevision: draft.baseRevision, viewedItemId: viewport.viewedItemId,
                   selectedChoiceId: draft.selectedChoiceId, items: draft.items,
                   conflictCopies: conflictBranches.flatMap(\.draft.items))
    }

    mutating func reconcile(_ remote: RemoteDraft, sent: DraftDocument?) {
        guard remote.draftVersion >= observedRemoteVersion else { return }
        observedRemoteVersion = remote.draftVersion
        conflictBranches = remote.conflictBranches
        if !unsynced || draft == sent || draft.synced == remote.draft {
            if draft.synced != remote.draft {
                draft = remote.draft.keepingLocalState(of: draft)
            }
            unsynced = false
            draftVersion = remote.draftVersion
        } else if sent?.synced == remote.draft {
            draftVersion = remote.draftVersion
        } else if sent == nil {
            acknowledge(remote)
        }
        if sent != nil || !unsynced {
            unacknowledged = nil
        }
    }

    mutating func acknowledge(_ remote: RemoteDraft) {
        guard remote.draftVersion >= draftVersion, unacknowledged == remote.draft else { return }
        draftVersion = remote.draftVersion
        unacknowledged = nil
    }
}

extension ContentDigest {
    init(hashing text: String) {
        stringValue = "sha256:" + SHA256.hash(data: Data(text.utf8)).hex
    }
}

public extension DraftDocument {
    func includes(_ scope: String) -> Bool {
        scopeExtensions.contains { $0.utf8.elementsEqual(scope.utf8) }
    }

    mutating func include(_ scope: String, _ included: Bool) {
        scopeExtensions.removeAll { $0.utf8.elementsEqual(scope.utf8) }
        if included {
            scopeExtensions.append(scope)
        }
    }
}
