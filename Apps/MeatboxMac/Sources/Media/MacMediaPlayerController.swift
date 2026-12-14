import AVFoundation
import MeatboxCore
import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

@Observable @MainActor
class MediaPlayerController {
    let player = AVPlayer()
    var state = MediaPlaybackState()
    var title = ""
    var failure = false
    private var clock: Any?
    private var observers: [NSObjectProtocol] = []
    #if os(iOS)
        let session = IOSAudioSessionCoordinator()
    #endif

    var instant: Int64 {
        let time = player.currentTime()
        return time.isNumeric ? time.convertScale(1000, method: .default).value : state.playheadMs
    }

    static func asset(
        file: URL,
        media: PresentMedia,
        type: String
    ) async throws -> AVURLAsset {
        let mime = BlindMetadataSanitizer.mimeType(type)
        guard let suffix = BlindMetadataSanitizer.fileExtension(for: mime)
            ?? UTType(mimeType: mime)?.preferredFilenameExtension
        else { throw InboxError.invalidMedia }
        let local = try await Task.detached {
            try BlindMetadataSanitizer.playbackFile(file, media: media, extension: suffix)
        }.value
        try Task.checkCancellation()
        let asset = AVURLAsset(url: local, options: [AVURLAssetOverrideMIMETypeKey: mime])
        guard try await asset.load(.isPlayable) else { throw InboxError.invalidMedia }
        return asset
    }

    func load(
        _ asset: AVURLAsset,
        title: String,
        blind: Bool,
        restoring state: MediaPlaybackState
    ) async throws {
        stop()
        let duration = try await asset.load(.duration)
        try Task.checkCancellation()
        self.state = state
        self.state.pause()
        self.title = title
        failure = false
        if duration.isNumeric {
            self.state.durationMs = duration.convertScale(1000, method: .default).value
        }
        let item = AVPlayerItem(asset: asset)
        prepare(item, blind: blind)
        player.replaceCurrentItem(with: item)
        rate(state.selectedRate)
        seek(state.playheadMs)
        observe(item)
    }

    func prepare(_: AVPlayerItem, blind: Bool) {
        player.allowsExternalPlayback = !blind
    }

    private func observe(_ item: AVPlayerItem) {
        let interval = CMTime(value: 1, timescale: 4)
        clock = player
            .addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        let events = [AVPlayerItem.didPlayToEndTimeNotification,
                      AVPlayerItem.failedToPlayToEndTimeNotification]
        for event in events {
            let center = NotificationCenter.default
            let token = center
                .addObserver(forName: event, object: item, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.pause()
                        self?.failure = event == AVPlayerItem.failedToPlayToEndTimeNotification
                    }
                }
            observers.append(token)
        }
    }

    private func tick() {
        state.seek(to: instant)
        if player.currentItem?.status == .failed {
            pause()
            failure = true
        }
    }

    func rate(_ selectedRate: Float) {
        state.selectRate(selectedRate)
        player.defaultRate = state.selectedRate
        if state.isPlaying {
            player.rate = state.selectedRate
            publish()
        }
    }

    func play() {
        guard player.currentItem != nil else { return }
        #if os(iOS)
            do { try session.activate(self) } catch {
                failure = true
                return
            }
        #endif
        if state.playheadMs == state.durationMs {
            seek(0)
        }
        state.play()
        player.play()
        publish()
    }

    func pause() {
        player.pause()
        state.pause()
        state.seek(to: instant)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(iOS)
            session.deactivate()
        #endif
    }

    func stop() {
        pause()
        if let clock {
            player.removeTimeObserver(clock)
        }
        clock = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        #if os(iOS)
            session.stop()
        #endif
        player.replaceCurrentItem(with: nil)
    }

    func skip(forward: Bool) {
        state.seek(to: instant)
        state.skip(forward: forward)
        seek(state.playheadMs)
    }

    func seek(_ milliseconds: Int64) {
        state.seek(to: milliseconds)
        let target = CMTime(value: state.playheadMs, timescale: 1000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        if state.isPlaying {
            publish()
        }
    }

    private func publish() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(state.playheadMs) / 1000,
            MPNowPlayingInfoPropertyPlaybackRate: state.selectedRate,
        ]
        if let duration = state.durationMs {
            info[MPMediaItemPropertyPlaybackDuration] = Double(duration) / 1000
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

extension AVPlayerLayer {
    func normalized(_ point: CGPoint) -> NormalizedPoint? {
        let rect = videoRect
        guard !rect.isEmpty, rect.contains(point) else { return nil }
        return try? NormalizedPoint(x: (point.x - rect.minX) / rect.width,
                                    y: (point.y - rect.minY) / rect.height)
    }
}

#if os(macOS)
    typealias MacMediaPlayerController = MediaPlayerController

    struct VideoSurface: NSViewRepresentable {
        let player: AVPlayer
        let select: (NormalizedPoint) -> Void

        final class Surface: NSView {
            let video = AVPlayerLayer()
            var select: ((NormalizedPoint) -> Void)?
            override var isFlipped: Bool {
                true
            }

            override func mouseDown(with event: NSEvent) {
                let point = convert(event.locationInWindow, from: nil)
                if let normalized = video.normalized(point) {
                    select?(normalized)
                }
            }
        }

        func makeNSView(context _: Context) -> Surface {
            let surface = Surface()
            surface.layer = surface.video
            surface.wantsLayer = true
            return surface
        }

        func updateNSView(_ surface: Surface, context _: Context) {
            surface.video.player = player
            surface.select = select
        }
    }
#endif
