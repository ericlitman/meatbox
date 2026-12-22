import AppKit
import MeatboxCore
import Security

@MainActor
final class MacNotificationController: NotificationController {
    private static var environment: PushEnvironment {
        signedEnvironment() ?? unsignedEnvironment
    }

    #if DEBUG
        private static let unsignedEnvironment = PushEnvironment.sandbox
    #else
        private static let unsignedEnvironment = PushEnvironment.production
    #endif

    private static func signedEnvironment() -> PushEnvironment? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(
                  staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info
              ) == errSecSuccess,
              let signing = info as? [String: Any],
              let entitlements = signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let value = entitlements["com.apple.developer.aps-environment"] as? String
        else { return nil }
        return PushEnvironment(apsEnvironment: value)
    }

    init(
        client: AppleNotificationCenter, transport: any PushInboxTransport, deviceId: DeviceId,
        workspace: MacWorkspace,
        transportFor: @escaping @MainActor (AccountId) -> (any PushInboxTransport)?
    ) {
        let store = workspace.store
        let probes = CardReadinessProbes.app(
            summaries: workspace.summaries,
            attachments: workspace.media
        )
        super.init(transport: transport, center: client, deviceId: deviceId,
                   platform: .macos, environment: Self.environment,
                   foreground: { [weak workspace] in
                       NSApp.isActive || workspace?.coordinator?.panel.active == true
                   }, transportFor: transportFor,
                   store: store, refreshInbox: { [weak workspace, weak store] event in
                       guard let workspace, let store,
                             workspace.store === store else { return false }
                       return await workspace.refresh(for: event)
                   }, readiness: CardReadinessCoordinator(probes: probes))
    }
}

extension MacWorkspace {
    func startLiveSync() {
        guard !preview, liveSync == nil, let store, let transport else { return }
        liveSync = LiveSyncSession(
            store: store, transport: transport,
            notifications: { [weak notifications] in notifications },
            refresh: { [weak self, weak store] in
                guard let self, let store, self.store === store else { return false }
                return await refresh()
            }
        )
        liveSync?.start()
    }

    func stopLiveSync() async {
        let session = liveSync
        liveSync = nil
        await session?.stop(releaseLease: true)
    }

    func wake() async {
        await stopLiveSync()
        if store == nil || preview {
            await refresh()
        } else if !switching {
            startLiveSync()
        }
    }
}
