import AppKit
import MeatboxCore
import Observation
import ServiceManagement
@preconcurrency import Sparkle

@MainActor @Observable
final class MacUpdaterController: NSObject, SPUUpdaterDelegate {
    @ObservationIgnored private var controller: SPUStandardUpdaterController!
    private let idleState: @MainActor () -> MacUpdateIdleState
    private var idleCheckTask: Task<Void, Never>?
    private var observationActive = false
    private var notificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var updaterObservations: [NSKeyValueObservation] = []
    private var updaterStateRevision = 0
    private var pendingInstall: (() -> Void)?
    private var installingSilently = false

    static func make(
        preview: Bool,
        bundle: Bundle = .main,
        idleState: @escaping @MainActor () -> MacUpdateIdleState
    ) -> MacUpdaterController? {
        guard MacUpdatePolicy.isConfigured(
            feedURL: bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            publicEDKey: bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            preview: preview
        ) else { return nil }
        return MacUpdaterController(idleState: idleState)
    }

    private init(idleState: @escaping @MainActor () -> MacUpdateIdleState) {
        self.idleState = idleState
        controller = nil
        super.init()
        controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil
        )
        observeUpdaterState()
    }

    var installedVersion: String {
        let short = Bundle.main
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let short, !short.isEmpty else { return build ?? "" }
        guard let build, !build.isEmpty else { return short }
        return "\(short) (\(build))"
    }

    var canCheckForUpdates: Bool {
        _ = updaterStateRevision
        return controller.updater.canCheckForUpdates
    }

    var automaticUpdates: Bool {
        _ = updaterStateRevision
        return controller.updater.automaticallyChecksForUpdates &&
            controller.updater.automaticallyDownloadsUpdates
    }

    var hasPendingInstall: Bool {
        pendingInstall != nil
    }

    var canInvokeCheck: Bool {
        MacUpdatePolicy.canInvokeCheck(
            canCheckForUpdates: canCheckForUpdates, hasPendingInstall: hasPendingInstall
        )
    }

    func start() {
        controller.startUpdater()
    }

    private func observeUpdaterState() {
        updaterObservations = [
            controller.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.updaterStateRevision &+= 1 }
            },
            controller.updater.observe(
                \.automaticallyChecksForUpdates, options: [.new]
            ) { [weak self] _, _ in
                Task { @MainActor in self?.updaterStateRevision &+= 1 }
            },
            controller.updater.observe(
                \.automaticallyDownloadsUpdates, options: [.new]
            ) { [weak self] _, _ in
                Task { @MainActor in self?.updaterStateRevision &+= 1 }
            },
        ]
    }

    func setAutomaticUpdates(_ enabled: Bool) {
        if enabled {
            controller.updater.automaticallyChecksForUpdates = true
            controller.updater.automaticallyDownloadsUpdates = true
            scheduleIdleCheck()
        } else {
            controller.updater.automaticallyDownloadsUpdates = false
            controller.updater.automaticallyChecksForUpdates = false
            if pendingInstall != nil {
                discardStagedUpdate()
            }
        }
    }

    func checkForUpdates(saveBeforePendingInstall: () -> Bool) {
        if controller.updater.canCheckForUpdates {
            controller.checkForUpdates(nil)
        } else if let handler = pendingInstall {
            guard saveBeforePendingInstall() else { return }
            pendingInstall = nil
            installingSilently = false
            handler()
        }
    }

    func scheduleIdleCheck() {
        idleCheckTask?.cancel()
        idleCheckTask = Task { @MainActor [weak self] in
            await Task.yield()
            self?.evaluateIdle()
        }
    }

    private func evaluateIdle() {
        guard MacUpdatePolicy.shouldInstallSilently(
            automaticUpdates: automaticUpdates,
            hasPendingInstall: pendingInstall != nil,
            state: idleState()
        ), let handler = pendingInstall else { return }
        pendingInstall = nil
        installingSilently = true
        handler()
        stopIdleObservation()
    }

    private func startIdleObservation() {
        guard !observationActive else { return }
        observationActive = true
        observeIdleState()
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.willCloseNotification,
            NSWindow.didEndSheetNotification,
            NSApplication.didResignActiveNotification,
        ]
        notificationTokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.scheduleIdleCheck() }
            }
        }
    }

    private func observeIdleState() {
        guard observationActive else { return }
        withObservationTracking {
            _ = idleState()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.observationActive else { return }
                self.scheduleIdleCheck()
                self.observeIdleState()
            }
        }
    }

    private func stopIdleObservation() {
        observationActive = false
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens.removeAll()
    }

    @preconcurrency nonisolated func updater(
        _: SPUUpdater, willInstallUpdateOnQuit _: SUAppcastItem,
        immediateInstallationBlock: @escaping @Sendable () -> Void
    ) -> Bool {
        MainActor.assumeIsolated {
            guard automaticUpdates else {
                discardStagedUpdate()
                return true
            }
            pendingInstall = immediateInstallationBlock
            startIdleObservation()
            scheduleIdleCheck()
            return true
        }
    }

    nonisolated func updaterWillRelaunchApplication(_: SPUUpdater) {
        MainActor.assumeIsolated {
            if installingSilently {
                UserDefaults.standard.set(true, forKey: "silentUpdateRelaunch")
            }
        }
    }

    nonisolated func updater(_: SPUUpdater, didAbortWithError _: Error) {
        MainActor.assumeIsolated { finishUpdateCycle() }
    }

    nonisolated func updater(
        _: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error _: Error?
    ) {
        MainActor.assumeIsolated { finishUpdateCycle() }
    }

    /// Sparkle offers no way to drop a staged silent update. Its installer job ignores SIGTERM and
    /// installs as soon as the app quits. Sparkle then ends the update cycle with an error.
    private func discardStagedUpdate() {
        pendingInstall = nil
        installingSilently = false
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        let label = "\(identifier)-sparkle-updater" as CFString
        let job = SMJobCopyDictionary(kSMDomainUserLaunchd, label)?
            .takeRetainedValue() as? [String: Any]
        guard let pid = job?["PID"] as? pid_t else { return }
        kill(pid, SIGKILL)
    }

    private func finishUpdateCycle() {
        pendingInstall = nil
        installingSilently = false
        UserDefaults.standard.removeObject(forKey: "silentUpdateRelaunch")
        stopIdleObservation()
    }
}
