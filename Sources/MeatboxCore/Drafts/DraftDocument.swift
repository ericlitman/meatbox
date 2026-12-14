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
        items = state.items.map(\.synced)
        scopeExtensions = []
        self.updatedAt = updatedAt
    }

    public func item(_ id: String, digest: ContentDigest) -> ItemDraft? {
        items.first { $0.itemId.utf8.elementsEqual(id.utf8) && !$0.isStale(against: digest) }
    }

    func matches(_ other: Self) -> Bool {
        accountId == other.accountId && requestId == other.requestId
            && baseRevision == other.baseRevision
    }

    var synced: Self {
        var copy = self
        copy.items = items.map(\.synced)
        return copy
    }
}

extension ItemDraft {
    var synced: Self {
        Self(itemId: itemId, attachmentDigest: attachmentDigest, note: note,
             pins: pins, viewport: nil, playheadMs: playheadMs, ratingDraft: ratingDraft)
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
    public let savedConflictBranchId: String
    public let conflictBranches: [DraftBranch]
}

public struct DraftViewport: Codable, Equatable, Sendable {
    public var viewedItemId: String?
    public var scrollAnchor: String?
    public var zoomScale = 1.0
    public var panOffset: NormalizedPoint?

    public init() {}
}

public struct LocalDraftRecord: Codable, Equatable, Sendable {
    public internal(set) var draft: DraftDocument
    public internal(set) var draftVersion: UInt64 = 0
    public internal(set) var conflictBranches: [DraftBranch] = []
    public internal(set) var unsynced = true
    public var viewport = DraftViewport()

    public var state: DraftState {
        DraftState(accountId: draft.accountId, requestId: draft.requestId,
                   baseRevision: draft.baseRevision, viewedItemId: viewport.viewedItemId,
                   selectedChoiceId: draft.selectedChoiceId, items: draft.items,
                   conflictCopies: conflictBranches.flatMap(\.draft.items))
    }

    mutating func reconcile(_ remote: RemoteDraft, sent: DraftDocument?) {
        for branch in remote.conflictBranches where !conflictBranches.contains(branch) {
            conflictBranches.append(branch)
        }
        guard remote.draftVersion >= draftVersion else { return }
        if unsynced, draft != sent, draft != remote.draft {
            if sent == nil, remote.draftVersion > draftVersion {
                let branch = DraftBranch(branchId: "remote-\(remote.draftVersion)",
                                         draft: remote.draft)
                if !conflictBranches.contains(branch) {
                    conflictBranches.append(branch)
                }
            }
        } else {
            draft = remote.draft
            unsynced = false
        }
        draftVersion = remote.draftVersion
    }
}
