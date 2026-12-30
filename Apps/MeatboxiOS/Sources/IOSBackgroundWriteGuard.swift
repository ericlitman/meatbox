import MeatboxCore
import os
import UIKit

struct BackgroundAssertion: Sendable {
    let end: @Sendable () -> Void

    static func begin(
        _ application: UIApplication,
        name: String,
        onExpire: @escaping @Sendable () -> Void
    ) -> Self? {
        let state = OSAllocatedUnfairLock(initialState: (
            id: UIBackgroundTaskIdentifier.invalid,
            ended: false
        ))
        let end: @Sendable () -> Void = {
            let id = state.withLock { current -> UIBackgroundTaskIdentifier in
                current.ended = true
                let active = current.id
                current.id = .invalid
                return active
            }
            if id != .invalid {
                application.endBackgroundTask(id)
            }
        }
        let id = application.beginBackgroundTask(withName: name) {
            onExpire()
            end()
        }
        guard id != .invalid else { return nil }
        let alreadyEnded = state.withLock { current -> Bool in
            if current.ended {
                return true
            }
            current.id = id
            return false
        }
        if alreadyEnded {
            application.endBackgroundTask(id)
            return nil
        }
        return Self(end: end)
    }
}

enum IOSBackgroundWriteGuard {
    private static let activeGate = OSAllocatedUnfairLock<BackgroundLockGate?>(initialState: nil)

    @MainActor
    static func register(_ application: UIApplication = .shared) {
        let gate = activeGate.withLock { existing in
            if let existing {
                return existing
            }
            let created = BackgroundLockGate { onExpire in
                BackgroundAssertion.begin(
                    application,
                    name: "MeatboxStoreWrite",
                    onExpire: onExpire
                )?.end
            }
            existing = created
            return created
        }
        SharedFileLock.registerBackgroundGate(gate)
    }

    static func rearm() {
        activeGate.withLock { $0 }?.rearm()
    }

    static func expireAndDrain() {
        activeGate.withLock { $0 }?.expireAndDrain()
    }

    @MainActor
    static func beginTask(
        _ application: UIApplication = .shared,
        named name: String,
        onExpire: @escaping @Sendable () -> Void
    ) -> BackgroundAssertion? {
        BackgroundAssertion.begin(application, name: name) {
            onExpire()
            expireAndDrain()
        }
    }
}
