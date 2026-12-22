import os
import UIKit

enum IOSBackgroundWriteGuard {
    static func start(_ application: UIApplication) -> @Sendable () -> Void {
        let state = OSAllocatedUnfairLock(initialState: (id: UIBackgroundTaskIdentifier.invalid,
                                                         expired: false))
        let finish: @Sendable () -> Void = {
            let id = state.withLock {
                let current = $0.id
                $0 = (.invalid, true)
                return current
            }
            if id != .invalid {
                application.endBackgroundTask(id)
            }
        }
        let id = application.beginBackgroundTask(withName: "MeatboxStoreWrite",
                                                 expirationHandler: finish)
        let expired = state.withLock {
            $0.id = id
            return $0.expired
        }
        if expired {
            finish()
        }
        return finish
    }
}
