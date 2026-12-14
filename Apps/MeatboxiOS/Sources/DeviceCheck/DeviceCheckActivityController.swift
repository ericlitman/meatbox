import ActivityKit
import CryptoKit
import Foundation
import MeatboxCore
import os

enum DeviceCheckActivityController {
    typealias Check = Activity<BuildCheckActivityAttributes>

    private struct Key: Hashable {
        let account: String
        let request: String
    }

    private static let expiries = OSAllocatedUnfairLock(initialState: [Key: Task<Void, Never>]())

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

    static func pinned(_ snapshot: DeviceCheckActivitySnapshot) -> Bool {
        Check.activities.contains { $0.attributes.identity == identity(snapshot) }
    }

    @MainActor static func pin(_ snapshot: DeviceCheckActivitySnapshot) throws {
        guard !pinned(snapshot), snapshot.expiresAt.map({ $0 > Date() }) ?? true else { return }
        let attributes = BuildCheckActivityAttributes(accountId: snapshot.accountId.stringValue,
                                                      requestId: snapshot.requestId.stringValue,
                                                      identity: identity(snapshot),
                                                      build: snapshot.displayBuild,
                                                      url: snapshot.returnURL)
        _ = try Check.request(attributes: attributes, content: content(snapshot), pushType: nil)
        expire(snapshot)
    }

    private static func expire(_ snapshot: DeviceCheckActivitySnapshot) {
        let key = Key(account: snapshot.accountId.stringValue,
                      request: snapshot.requestId.stringValue)
        let timer = snapshot.expiresAt.map { expiry in
            Task {
                try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                for activity in activities(snapshot.accountId, snapshot.requestId) {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        let previous = expiries.withLock { timers in
            defer { timers[key] = timer }
            return timers[key]
        }
        previous?.cancel()
    }

    private static func activities(_ account: AccountId, _ request: RequestId) -> [Check] {
        Check.activities.filter {
            $0.attributes.accountId == account.stringValue
                && $0.attributes.requestId == request.stringValue
        }
    }

    static func end(_ request: DecisionRequest) async {
        let key = Key(account: request.authority.recipientId.stringValue,
                      request: request.identity.requestId.stringValue)
        expiries.withLock { $0.removeValue(forKey: key) }?.cancel()
        for activity in activities(request.authority.recipientId, request.identity.requestId) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    static func update(_ snapshot: DeviceCheckActivitySnapshot) async {
        let pinned = activities(snapshot.accountId, snapshot.requestId)
        for activity in pinned {
            await reconcile(activity, with: snapshot)
        }
        if !pinned.isEmpty {
            expire(snapshot)
        }
    }

    static func endExpired(now: Date = Date()) async {
        for activity in Check.activities where activity.content.staleDate ?? .distantFuture <= now {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    static func reconcileActiveActivities(_ open: [DeviceCheckActivitySnapshot]) async {
        for activity in Check.activities {
            let current = open.first { identity($0) == activity.attributes.identity }
            await reconcile(activity, with: current)
        }
    }

    private static func reconcile(
        _ activity: Check,
        with current: DeviceCheckActivitySnapshot?
    ) async {
        guard let current, identity(current) == activity.attributes.identity,
              current.expiresAt.map({ $0 > Date() }) ?? true
        else {
            await activity.end(nil, dismissalPolicy: .immediate)
            return
        }
        await activity.update(content(current))
    }
}
