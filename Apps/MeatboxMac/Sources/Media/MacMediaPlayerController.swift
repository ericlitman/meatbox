import AVFoundation
import MeatboxCore
import MeatboxMedia
import MediaPlayer
import SwiftUI

struct Playback {
    let asset: AVURLAsset
    let lease: PlaybackLease
}

extension AVAsset {
    func displayAspectRatio() async -> CGFloat {
        guard let track = try? await loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
        else { return VideoGeometry.fallbackAspectRatio }
        return VideoGeometry.aspectRatio(naturalSize: size, preferredTransform: transform)
    }
}

@Observable @MainActor
class MediaPlayerController {
    let player = AVPlayer()
    var state = MediaPlaybackState()
    var title = ""
    var failure = false
    private(set) var aspectRatio = VideoGeometry.fallbackAspectRatio
    private var showsNowPlaying = false
    private var clock: Any?
    private var lease: PlaybackLease?
    private var observers: [NSObjectProtocol] = []
    #if os(iOS)
        let session = IOSAudioSessionCoordinator()
    #endif

    var instant: Int64 {
        let time = player.currentTime()
        return time.isNumeric ? time.convertScale(1000, method: .default).value : state.playheadMs
    }

    static func playback(
        _ media: PresentMedia,
        mediaType: String,
        blind: Bool,
        store: AttachmentStore,
        refresh: Bool
    ) async throws -> Playback {
        let mime = BlindMetadataSanitizer.mimeType(mediaType)
        guard blind else {
            let lease = try await store.lease(for: media)
            return Playback(asset: AVURLAsset(url: lease.url,
                                              options: [AVURLAssetOverrideMIMETypeKey: mime]),
                            lease: lease)
        }
        let video = mime.hasPrefix("video/")
        let make: @Sendable (URL, URL) async throws -> Void = {
            try await BlindPlaybackSanitizer.sanitize(source: $0, mimeType: mime, to: $1)
        }
        let lease = try await store.playable(media, variant: "blind",
                                             pathExtension: video ? "mov" : "caf",
                                             refresh: refresh, make: make)
        let type = video ? "video/quicktime" : "audio/x-caf"
        let asset = AVURLAsset(url: lease.url, options: [AVURLAssetOverrideMIMETypeKey: type])
        guard try await asset.load(.isPlayable) else { throw InboxError.invalidMedia }
        return Playback(asset: asset, lease: lease)
    }

    func load(
        _ playback: Playback,
        title: String,
        blind: Bool,
        restoring state: MediaPlaybackState
    ) async throws {
        stop()
        let duration = try await playback.asset.load(.duration)
        let aspectRatio = await playback.asset.displayAspectRatio()
        try Task.checkCancellation()
        lease = playback.lease
        self.aspectRatio = aspectRatio
        self.state = state
        self.state.pause()
        self.title = blind ? "Blind review" : title
        failure = false
        if duration.isNumeric {
            self.state.durationMs = duration.convertScale(1000, method: .default).value
        }
        let item = AVPlayerItem(asset: playback.asset)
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
        let center = NotificationCenter.default
        for event in events {
            let token = center
                .addObserver(forName: event, object: item, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.pause()
                        self?.failure = event == AVPlayerItem.failedToPlayToEndTimeNotification
                    }
                }
            observers.append(token)
        }
        let rateChange = AVPlayer.rateDidChangeNotification
        let stopped = center
            .addObserver(forName: rateChange, object: player, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.state.isPlaying, self.player.rate == 0 else { return }
                    self.pause()
                }
            }
        observers.append(stopped)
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
        showsNowPlaying = true
        publish()
    }

    func pause() {
        state.pause()
        player.pause()
        state.seek(to: instant)
        if showsNowPlaying {
            publish()
        }
    }

    func rest() {
        pause()
        guard showsNowPlaying else { return }
        showsNowPlaying = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(iOS)
            session.stop()
        #endif
    }

    func stop() {
        rest()
        if let clock {
            player.removeTimeObserver(clock)
        }
        clock = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        player.replaceCurrentItem(with: nil)
        lease = nil
    }

    func skip(forward: Bool) {
        state.seek(to: instant)
        state.skip(forward: forward)
        seek(state.playheadMs)
    }

    func scrub(_ milliseconds: Int64) {
        state.scrub(to: milliseconds)
        seek(state.playheadMs)
    }

    func seek(_ milliseconds: Int64) {
        state.seek(to: milliseconds)
        let target = CMTime(value: state.playheadMs, timescale: 1000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        if showsNowPlaying {
            publish()
        }
    }

    private func publish() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(state.playheadMs) / 1000,
            MPNowPlayingInfoPropertyPlaybackRate: state.isPlaying ? state.selectedRate : 0,
        ]
        if let duration = state.durationMs {
            info[MPMediaItemPropertyPlaybackDuration] = Double(duration) / 1000
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

@MainActor final class EvidencePlayers {
    var byKey: [String: MediaPlayerController] = [:]
    #if os(macOS)
        var system: [String: AVPlayer] = [:]
    #endif
    var inspecting = false

    func pause() {
        byKey.values.forEach { $0.rest() }
        #if os(macOS)
            system.values.forEach { $0.pause() }
        #endif
    }

    deinit {
        if !byKey.isEmpty {
            Task { @MainActor [byKey] in byKey.values.forEach { $0.stop() } }
        }
        #if os(macOS)
            if !system.isEmpty {
                Task { @MainActor [system] in system.values.forEach { $0.pause() } }
            }
        #endif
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

struct VideoPicture: View {
    let controller: MediaPlayerController
    let label: String
    var select: ((NormalizedPoint) -> Void)?

    var body: some View {
        VideoSurface(player: controller.player, select: select)
            .aspectRatio(controller.aspectRatio, contentMode: .fit)
            .accessibilityLabel(label)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PlaybackControls: View {
    let controller: MediaPlayerController
    let label: String
    var peaks: [UInt8]?
    var interact: (Bool) -> Void = { _ in }
    @AppStorage("playbackRate") private var rate = 1.0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let duration = controller.state.durationMs, duration > 0 {
                timeline(duration: duration)
            }
            buttons
        }
    }

    private var buttons: some View {
        HStack {
            Button("Back 10 seconds", systemImage: "gobackward.10") {
                controller.skip(forward: false)
                interact(false)
            }
            let playing = controller.state.isPlaying
            Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                controller.state.isPlaying ? controller.pause() : controller.play()
            }
            Button("Forward 10 seconds", systemImage: "goforward.10") {
                controller.skip(forward: true)
                interact(false)
            }
            speed
        }
        .labelStyle(.iconOnly)
        .buttonStyle(ReaderButton())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private var speed: some View {
        let picker = Picker(
            "Speed",
            selection: Binding(get: { controller.state.selectedRate }, set: {
                controller.rate($0)
                rate = Double(controller.state.selectedRate)
                interact(false)
            })
        ) {
            ForEach(MediaPlaybackState.rates, id: \.self) { rate in
                Text("\(rate.formatted())×").tag(rate)
            }
        }
        #if os(macOS)
            return picker.pickerStyle(.menu)
        #else
            let current = "\(controller.state.selectedRate.formatted())×"
            return Menu { picker.pickerStyle(.inline).labelsHidden() } label: {
                HStack(spacing: 4) {
                    Text(current)
                    Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                }.font(.body).padding(.horizontal, 12)
            }.menuOrder(.fixed).buttonStyle(ReaderButton(link: true))
                .accessibilityLabel("Speed, \(current)")
        #endif
    }

    @ViewBuilder private func timeline(duration: Int64) -> some View {
        if let peaks, !peaks.isEmpty {
            Canvas { context, size in
                let width = size.width / CGFloat(peaks.count)
                for (index, value) in peaks.enumerated() {
                    let height = CGFloat(value) / 255 * size.height
                    let rect = CGRect(x: CGFloat(index) * width, y: (size.height - height) / 2,
                                      width: width, height: height)
                    context.fill(Path(rect), with: .color(.meatbox))
                }
            }
            .frame(height: 44)
            .accessibilityHidden(true)
        }
        Slider(value: Binding(get: { Double(controller.state.playheadMs) }, set: {
            controller.scrub(Int64($0))
        }), in: 0 ... Double(duration)) { Text("Seek") } onEditingChanged: { interact($0) }
        HStack {
            Text(playbackTime(UInt64(clamping: controller.state.playheadMs)))
            Spacer()
            Text(playbackTime(UInt64(clamping: duration)))
        }.font(Appearance.metadata).monospacedDigit()
    }
}

#if os(macOS)
    typealias MacMediaPlayerController = MediaPlayerController

    struct VideoSurface: NSViewRepresentable {
        let player: AVPlayer
        var select: ((NormalizedPoint) -> Void)?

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
            surface.video.videoGravity = .resizeAspect
            surface.video.player = player
            surface.select = select
        }
    }
#endif
