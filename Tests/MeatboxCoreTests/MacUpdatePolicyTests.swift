#if os(macOS)
    import MeatboxCore
    import Testing

    struct MacUpdatePolicyTests {
        @Test func configurationRequiresFeedAndKeyOutsidePreview() {
            #expect(!MacUpdatePolicy.isConfigured(feedURL: nil, publicEDKey: "key", preview: false))
            #expect(!MacUpdatePolicy.isConfigured(
                feedURL: "feed",
                publicEDKey: nil,
                preview: false
            ))
            #expect(!MacUpdatePolicy.isConfigured(
                feedURL: "  ",
                publicEDKey: "key",
                preview: false
            ))
            #expect(!MacUpdatePolicy.isConfigured(
                feedURL: "feed",
                publicEDKey: "  ",
                preview: false
            ))
            #expect(!MacUpdatePolicy.isConfigured(
                feedURL: "feed",
                publicEDKey: "key",
                preview: true
            ))
            #expect(MacUpdatePolicy.isConfigured(
                feedURL: " feed ",
                publicEDKey: " key ",
                preview: false
            ))
        }

        @Test func installRequiresEveryIdleCondition() {
            let idle = MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: true)
            #expect(MacUpdatePolicy.shouldInstallSilently(
                automaticUpdates: true, hasPendingInstall: true, state: idle
            ))
            #expect(!MacUpdatePolicy.shouldInstallSilently(
                automaticUpdates: false, hasPendingInstall: true, state: idle
            ))
            #expect(!MacUpdatePolicy.shouldInstallSilently(
                automaticUpdates: true, hasPendingInstall: false, state: idle
            ))
            for state in [
                MacUpdateIdleState(restored: false, notchCollapsed: true, notchSettled: true),
                MacUpdateIdleState(restored: true, notchCollapsed: false, notchSettled: true),
                MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: false),
                MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: true,
                                   detachedWindowOpen: true),
                MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: true,
                                   settingsWindowOpen: true),
                MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: true,
                                   otherWindowOrSheetOpen: true),
                MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: true,
                                   answerInProgress: true),
                MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: true,
                                   setupInProgress: true),
                MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: true,
                                   pairingInProgress: true),
                MacUpdateIdleState(restored: true, notchCollapsed: true, notchSettled: true,
                                   navigationInProgress: true),
            ] {
                #expect(!MacUpdatePolicy.shouldInstallSilently(
                    automaticUpdates: true, hasPendingInstall: true, state: state
                ))
            }
        }

        @Test func checkCanUsePendingInstallWhenSparkleCannotCheck() {
            #expect(MacUpdatePolicy.canInvokeCheck(
                canCheckForUpdates: false,
                hasPendingInstall: true
            ))
            #expect(MacUpdatePolicy.canInvokeCheck(
                canCheckForUpdates: true,
                hasPendingInstall: false
            ))
            #expect(!MacUpdatePolicy.canInvokeCheck(
                canCheckForUpdates: false,
                hasPendingInstall: false
            ))
        }
    }
#endif
