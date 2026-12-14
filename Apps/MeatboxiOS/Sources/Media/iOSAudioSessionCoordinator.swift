import AVFoundation
import MediaPlayer

@MainActor
final class IOSAudioSessionCoordinator {
    private let audio = AVAudioSession.sharedInstance()
    private var active = false
    private var observers: [NSObjectProtocol] = []
    private var targets: [(MPRemoteCommand, Any)] = []

    func activate(_ controller: MediaPlayerController) throws {
        try audio.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio, options: [])
        try audio.setActive(true)
        active = true
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let route = AVAudioSession.routeChangeNotification
        let began = AVAudioSession.interruptionNotification
        let loss = center
            .addObserver(forName: route, object: audio, queue: .main) { [weak controller] event in
                let reason = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    MainActor.assumeIsolated { controller?.pause() }
                }
            }
        let pause = center
            .addObserver(forName: began, object: audio, queue: .main) { [weak controller] _ in
                MainActor.assumeIsolated { controller?.pause() }
            }
        observers = [loss, pause]
        let commands = MPRemoteCommandCenter.shared()
        commands.skipBackwardCommand.preferredIntervals = [10]
        commands.skipForwardCommand.preferredIntervals = [10]
        bind(commands.playCommand) { [weak controller] in controller?.play() }
        bind(commands.pauseCommand) { [weak controller] in controller?.pause() }
        bind(commands.skipBackwardCommand) { [weak controller] in controller?.skip(forward: false) }
        bind(commands.skipForwardCommand) { [weak controller] in controller?.skip(forward: true) }
    }

    private func bind(
        _ command: MPRemoteCommand,
        action: @escaping @MainActor @Sendable () -> Void
    ) {
        let target = command.addTarget { _ in
            Task { @MainActor in action() }
            return .success
        }
        targets.append((command, target))
    }

    private func deactivate() {
        guard active else { return }
        try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        active = false
    }

    func stop() {
        deactivate()
        for (command, token) in targets {
            command.removeTarget(token)
        }
        targets.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }
}
