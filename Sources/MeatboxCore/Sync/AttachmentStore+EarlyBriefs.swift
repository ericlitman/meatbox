import Foundation

extension InboxCache {
    func waitingBriefs(now: Date = Date()) -> [PresentMedia] {
        var seen: Set<PresentMedia> = []
        return InboxOrdering.project(self, freshness: .live, now: now)[.toAnswer]
            .compactMap { requests[$0.id] }
            .flatMap { request in
                request.evidence.attachments.compactMap { item in
                    guard item.isHTML, !request.blinded || item.blindSafe,
                          case let .present(media) = item.availability else { return nil }
                    return media
                }
            }
            .filter { seen.insert($0).inserted }
    }
}

struct EarlyDownload {
    let key: TransferKey
    let task: Task<Void, Never>
    var preempted = false
}

struct EarlyDownloadState {
    var foreground = 0
    var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var current: EarlyDownload?
}

extension AttachmentStore {
    func pauseEarly(keeping key: TransferKey) {
        early.foreground += 1
        guard let current = early.current, current.key != key else { return }
        early.current?.preempted = true
        current.task.cancel()
    }

    func resumeEarly() {
        early.foreground -= 1
        guard early.foreground == 0 else { return }
        for waiter in early.waiters.values {
            waiter.resume()
        }
        early.waiters.removeAll()
    }

    func downloadEarly(_ media: PresentMedia) async -> Bool {
        guard case let .server(transport) = source, media.byteSize.value <= byteLimit,
              !FileManager.default.fileExists(atPath: account.blob(media.digest).path)
        else { return true }
        guard early.foreground == 0 else {
            await waitForForegroundToDrain()
            return false
        }
        let waiter = UUID()
        let transfer = join(media, over: transport, waiter: waiter, progress: { _ in })
        let task = Task { _ = try? await transfer.wait(waiter) }
        early.current = EarlyDownload(key: transfer.key, task: task)
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard let current = early.current, current.task == task else { return true }
        early.current = nil
        guard current.preempted, !Task.isCancelled else { return true }
        await waitForForegroundToDrain()
        return false
    }

    private func waitForForegroundToDrain() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if early.foreground > 0, !Task.isCancelled {
                    early.waiters[id] = continuation
                } else {
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { await stopWaiting(id) }
        }
    }

    private func stopWaiting(_ id: UUID) {
        early.waiters.removeValue(forKey: id)?.resume()
    }
}
