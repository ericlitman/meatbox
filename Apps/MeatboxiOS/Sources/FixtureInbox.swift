import Foundation
import MeatboxCore

actor FixtureInbox: InboxTransport {
    private struct Entry: Decodable {
        let request: VersionedDecisionRequest
        let draft: RemoteDraft?
    }

    private let drafts: [RemoteDraft]
    let accountId: AccountId?
    let unsupported: [UnsupportedEnvelope]
    private let requests: [DecisionRequest]
    private let source: URL
    private var cursor: UInt64 = 0
    private var pendingChanges: [SyncChange] = []

    init(path: String) throws {
        source = URL(filePath: path)
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: source))
        drafts = entries.compactMap(\.draft)
        requests = entries.compactMap {
            if case let .supported(value) = $0.request {
                return value
            }
            return nil
        }
        unsupported = entries.compactMap {
            if case let .unsupported(value) = $0.request {
                return value
            }
            return nil
        }
        accountId = try requests.first?.authority.recipientId ?? AccountId(UUID().uuidString)
    }

    @MainActor func store(root: URL? = nil) throws -> InboxStore {
        guard let accountId else { throw InboxError.wrongAccount }
        let directory = root ?? URL.cachesDirectory.appending(path: "preview")
            .appending(component: source.lastPathComponent)
        let account = AccountDirectory(root: directory, accountId: accountId)
        return try InboxStore(engine: SyncEngine(account: account, transport: self),
                              persistSummaries: false)
    }

    func snapshot() throws -> SyncSnapshot {
        try decodeFields([
            "cursor": .number(0), "configVersion": .number(1), "projects": .array([]),
            "requests": JSONValue(encoding: requests), "deliveryStates": .array([]),
            "drafts": JSONValue(encoding: drafts),
        ])
    }

    func changes(cursor: UInt64) throws -> SyncPage {
        let updates = pendingChanges.filter { $0.seq > cursor }
        let next = max(cursor, self.cursor)
        return try decodeFields([
            "cursor": .number(Decimal(next)), "configVersion": .number(1),
            "hasMore": .bool(false), "changes": JSONValue(encoding: updates),
        ])
    }

    func config(etag _: String?) async throws -> (config: InboxConfig, etag: String)? {
        nil
    }

    func submit(_ pending: PendingSubmission) throws -> SubmissionReceipt {
        guard let request = requests.first(where: { $0.identity.requestId == pending.requestId })
        else { throw InboxError.invalidAction("fixture") }
        let event = JSONValue.string(UUID().uuidString)
        let payload: EventPayload
        let outcome: TerminalOutcome?
        if case let .askBack(question, _, _) = pending.operation {
            try record(.waitingForReply, asking: question, for: request)
            payload = .clarificationQuestion(question)
            outcome = nil
        } else if case .stopWaiting = pending.operation {
            let waiting = latest(request)
            guard let question = waiting.clarifications.last?.question
            else { throw InboxError.invalidAction("fixture") }
            try record(.open, for: waiting)
            payload = .clarificationQuestion(question)
            outcome = nil
        } else {
            let submission: AnswerSubmission
            if case let .correct(value) = pending.operation {
                submission = value.submission
            } else if case let .answer(value) = pending.operation {
                submission = value
            } else {
                throw InboxError.invalidAction("fixture")
            }
            let record: AnswerRecord = try decodeFields([
                "eventId": event, "answeredAt": .string(Date().ISO8601Format()),
                "submission": JSONValue(encoding: submission),
            ])
            payload = .answer(record)
            outcome = .answered(record)
        }
        return try decodeFields([
            "outcome": JSONValue(encoding: outcome),
            "currentRevision": JSONValue(encoding: request.revision.revision),
            "event": .object([
                "eventId": event, "delivery": .string("acknowledged"),
                "ownerConsumerId": JSONValue(encoding: request.returnRoute.ownerConsumerId),
                "conversationId": JSONValue(encoding: request.identity.conversationId),
                "payload": JSONValue(encoding: payload),
            ]),
        ])
    }

    private func latest(_ request: DecisionRequest) -> DecisionRequest {
        for change in pendingChanges.reversed() {
            guard case let .supported(changed)? = change.request else { continue }
            if changed.identity == request.identity {
                return changed
            }
        }
        return request
    }

    private func record(
        _ state: RequestState, asking question: ClarificationQuestion? = nil,
        for request: DecisionRequest
    ) throws {
        guard case var .object(fields) = try JSONValue(encoding: request),
              case var .object(revision) = fields["revision"]
        else { throw InboxError.invalidAction("fixture") }
        let now = try Timestamp(Date().ISO8601Format())
        revision["state"] = .string(state.rawValue)
        revision["updatedAt"] = .string(max(now, request.revision.updatedAt).stringValue)
        fields["revision"] = .object(revision)
        if let question {
            var clarifications: [JSONValue] =
                if case let .array(existing) = fields["clarifications"] {
                    existing
                } else {
                    []
                }
            try clarifications.append(.object(["question": JSONValue(encoding: question)]))
            fields["clarifications"] = .array(clarifications)
        }
        cursor += 1
        let change: SyncChange = try decodeFields([
            "seq": .number(Decimal(cursor)),
            "request": .object(fields),
        ])
        pendingChanges.append(change)
    }
}

struct SampleSessionState {
    var directory: URL?
    var task: Task<Void, Never>?
    var loadId: UUID?
    var pendingStore: InboxStore?
}

private struct PreparedSampleStore {
    let store: InboxStore
    let url: URL
    let root: URL
    let envelopes: [UnsupportedEnvelope]
}

extension IOSAppCoordinator {
    var shouldBrowse: Bool {
        storageError == nil && !starting && demo == nil && !openingSample
    }

    var canOpenSampleInbox: Bool {
        storageError == nil && accountId == nil && accounts.isEmpty && !joining && !starting
            && demo == nil && !openingSample && !enrollingAutomatically
    }

    func openSampleInbox() {
        guard canOpenSampleInbox else { return }
        approval.stop()
        foreground?.cancel()
        accountEpoch += 1
        let epoch = accountEpoch
        let loadId = UUID()
        sample.loadId = loadId
        openingSample = true
        error = nil
        sample.task?.cancel()
        sample.task = Task { await loadSampleInbox(loadId: loadId, epoch: epoch) }
    }

    private func loadSampleInbox(loadId: UUID, epoch: UInt64) async {
        var candidate: InboxStore?
        var sessionRoot: URL?
        defer {
            if sample.loadId == loadId {
                sample.loadId = nil
                sample.task = nil
                openingSample = false
            }
        }
        guard !Task.isCancelled, sample.loadId == loadId, epoch == accountEpoch,
              accountId == nil, accounts.isEmpty, !joining, demo == nil else { return }
        do {
            let prepared = try prepareSampleStore()
            candidate = prepared.store
            sessionRoot = prepared.root
            sample.pendingStore = prepared.store
            try await prepared.store.refresh()
            try Task.checkCancellation()
            let ready = sample.loadId == loadId && epoch == accountEpoch
                && sample.pendingStore === prepared.store && accountId == nil
                && accounts.isEmpty && !joining && demo == nil
            guard ready else {
                discardSampleCandidate(prepared.store, at: prepared.root)
                return
            }
            commitSampleStore(prepared)
        } catch where Task.isCancelled || sample.loadId != loadId || epoch != accountEpoch {
            discardSampleCandidate(candidate, at: sessionRoot)
        } catch {
            discardSampleCandidate(candidate, at: sessionRoot)
            self.error = "Couldn’t open the sample inbox. Try again."
        }
    }

    private func prepareSampleStore() throws -> PreparedSampleStore {
        guard let url = Bundle.main.url(
            forResource: "inbox", withExtension: "json", subdirectory: "decision-cards"
        ) else { throw CocoaError(.fileNoSuchFile) }
        let base = URL.cachesDirectory.appending(path: "sample-inbox")
        if let stale = try? FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: nil
        ) {
            for entry in stale where entry != sample.directory {
                try? FileManager.default.removeItem(at: entry)
            }
        }
        let fixtures = try FixtureInbox(path: url.path)
        let root = base.appending(component: UUID().uuidString)
        let preview = try fixtures.store(root: root)
        return PreparedSampleStore(store: preview, url: url, root: root,
                                   envelopes: fixtures.unsupported)
    }

    private func commitSampleStore(_ prepared: PreparedSampleStore) {
        sample.pendingStore = nil
        sample.directory = prepared.root
        attachments = AttachmentStore(
            fixturesAt: prepared.url, account: prepared.store.engine.drafts.account
        )
        unsupported = prepared.envelopes
        summaries.clear()
        path = []
        settings = false
        pairing = false
        pairingLink = ""
        confirmation = nil
        returnedFromSample = false
        interactiveDemo = true
        demo = prepared.store
    }

    private func discardSampleCandidate(_ candidate: InboxStore?, at root: URL?) {
        if let candidate {
            try? candidate.close()
            if sample.pendingStore === candidate {
                sample.pendingStore = nil
            }
        }
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    func leaveSampleInbox() {
        guard interactiveDemo || openingSample || sample.task != nil || sample.directory != nil
        else { return }
        accountEpoch += 1
        sample.loadId = nil
        sample.task?.cancel()
        sample.task = nil
        openingSample = false
        let pending = sample.pendingStore
        sample.pendingStore = nil
        try? pending?.close()
        let activeDemo = interactiveDemo ? demo : nil
        let directory = sample.directory
        sample.directory = nil
        settings = false
        path = []
        confirmation = nil
        unsupported = []
        attachments = nil
        summaries.clear()
        interactiveDemo = false
        if activeDemo != nil {
            returnedFromSample = true
            demo = nil
        }
        if let activeDemo {
            try? activeDemo.close()
        }
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
