import Foundation
import MeatboxCore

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
