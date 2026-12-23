#if os(macOS)
    public struct MacUpdateIdleState: Equatable, Sendable {
        public var restored: Bool
        public var notchCollapsed: Bool
        public var notchSettled: Bool
        public var detachedWindowOpen: Bool
        public var settingsWindowOpen: Bool
        public var otherWindowOrSheetOpen: Bool
        public var answerInProgress: Bool
        public var setupInProgress: Bool
        public var pairingInProgress: Bool
        public var navigationInProgress: Bool

        public init(
            restored: Bool = false,
            notchCollapsed: Bool = false,
            notchSettled: Bool = false,
            detachedWindowOpen: Bool = false,
            settingsWindowOpen: Bool = false,
            otherWindowOrSheetOpen: Bool = false,
            answerInProgress: Bool = false,
            setupInProgress: Bool = false,
            pairingInProgress: Bool = false,
            navigationInProgress: Bool = false
        ) {
            self.restored = restored
            self.notchCollapsed = notchCollapsed
            self.notchSettled = notchSettled
            self.detachedWindowOpen = detachedWindowOpen
            self.settingsWindowOpen = settingsWindowOpen
            self.otherWindowOrSheetOpen = otherWindowOrSheetOpen
            self.answerInProgress = answerInProgress
            self.setupInProgress = setupInProgress
            self.pairingInProgress = pairingInProgress
            self.navigationInProgress = navigationInProgress
        }

        public var isIdle: Bool {
            restored && notchCollapsed && notchSettled && !detachedWindowOpen &&
                !settingsWindowOpen && !otherWindowOrSheetOpen && !answerInProgress &&
                !setupInProgress && !pairingInProgress && !navigationInProgress
        }
    }

    public enum MacUpdatePolicy {
        public static func isConfigured(
            feedURL: String?, publicEDKey: String?, preview: Bool
        ) -> Bool {
            guard !preview else { return false }
            guard let feedURL, let publicEDKey else { return false }
            return !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !publicEDKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        public static func shouldInstallSilently(
            automaticUpdates: Bool, hasPendingInstall: Bool, state: MacUpdateIdleState
        ) -> Bool {
            automaticUpdates && hasPendingInstall && state.isIdle
        }

        public static func canInvokeCheck(
            canCheckForUpdates: Bool, hasPendingInstall: Bool
        ) -> Bool {
            canCheckForUpdates || hasPendingInstall
        }
    }
#endif
