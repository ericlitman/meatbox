import ActivityKit
import CryptoKit
import Foundation
import MeatboxCore
import os

enum DeviceCheckActivityController {
    typealias Check = Activity<BuildCheckActivityAttributes>

    private struct Schedule {
        var generation = 0
        var timer: Task<Void, Never>?
    }

    private static let schedule = OSAllocatedUnfairLock(initialState: Schedule())

    private static func identity(_ snapshot: DeviceCheckActivitySnapshot) -> String {
        let parts = [snapshot.accountId.stringValue, snapshot.requestId.stringValue, snapshot.build]
        let bytes = Data(parts.joined(separator: "\u{0}").utf8)
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    private static func content(
        _ snapshot: DeviceCheckActivitySnapshot
    ) -> ActivityContent<BuildCheckActivityAttributes.ContentState> {
        ActivityContent(state: .init(checked: snapshot.checked, total: snapshot.total),
                        staleDate: snapshot.expiresAt)
    }

    private static func activities(_ request: DecisionRequest) -> [Check] {
        Check.activities.filter {
            $0.attributes.accountId == request.authority.recipientId.stringValue
                && $0.attributes.requestId == request.identity.requestId.stringValue
        }
    }

    static func pinned(_ request: DecisionRequest) -> Bool {
        !activities(request).isEmpty
    }

    @MainActor static func pin(_ snapshot: DeviceCheckActivitySnapshot) throws {
        guard !Check.activities.contains(where: { $0.attributes.identity == identity(snapshot) }),
              snapshot.expiresAt.map({ $0 > Date() }) ?? true else { return }
        let attributes = BuildCheckActivityAttributes(accountId: snapshot.accountId.stringValue,
                                                      requestId: snapshot.requestId.stringValue,
                                                      identity: identity(snapshot),
                                                      build: snapshot.displayBuild,
                                                      url: snapshot.returnURL)
        _ = try Check.request(attributes: attributes, content: content(snapshot), pushType: nil)
        Task { await sweep() }
    }

    static func reconcile(
        _ request: DecisionRequest,
        snapshot: DeviceCheckActivitySnapshot?
    ) async {
        let live = snapshot.flatMap { $0.expiresAt.map { $0 > Date() } ?? true ? $0 : nil }
        for activity in activities(request) {
            if let live, identity(live) == activity.attributes.identity {
                await activity.update(content(live))
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        await sweep()
    }

    static func sweep(now: Date = Date()) async {
        let generation = schedule.withLock { current in
            current.generation += 1
            return current.generation
        }
        for activity in Check.activities {
            if let stale = activity.content.staleDate, stale <= now {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        let next = Check.activities.compactMap(\.content.staleDate).filter { $0 > now }.min()
        schedule.withLock { current -> Task<Void, Never>? in
            guard current.generation == generation else { return nil }
            defer { current.timer = next.map(expiry) }
            return current.timer
        }?.cancel()
    }

    private static func expiry(at date: Date) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await sweep()
        }
    }
}
