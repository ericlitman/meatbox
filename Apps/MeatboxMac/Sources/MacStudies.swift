import AVKit
import Combine
import MeatboxCore
import SwiftUI
import UniformTypeIdentifiers

struct MacEvidenceView: View {
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady
    let request: DecisionRequest
    let item: Attachment
    let workspace: MacWorkspace
    @Environment(\.evidencePlayers) private var players
    private var blind: Bool {
        request.blinded
    }

    @State private var expanded = false
    @State private var text: EvidenceText?
    @State private var lease: PlaybackLease?
    @State private var failure = false
    @State private var player: AVPlayer?
    @State private var videoView: AVPlayerView?
    @State private var poster: CGImage?

    var body: some View {
        if !heavyAttachmentsReady {
            EvidenceLoading(item: item, blind: blind)
        } else if item.isHTML {
            BriefEvidence(request: request, item: item, files: workspace.media)
                .environment(\.attachmentRefreshes, workspace.manualRefreshes)
        } else {
            ordinary
        }
    }

    private var ordinary: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !blind {
                if let date = item.asOf {
                    Text("As of \(date.date.inboxTimestamp)").font(Appearance.metadata)
                        .monospacedDigit()
                }
            }
            switch item.availability {
            case let .missing(reason):
                EvidenceProblem(item: item, blind: blind,
                                message: blind ? "Missing evidence" : reason.reason)
            case let .present(content):
                if let lease {
                    evidence(lease.url)
                } else if failure || workspace.media == nil {
                    EvidenceProblem(item: item, blind: blind, message: "Evidence unavailable") {
                        failure = false
                    }
                } else {
                    EvidenceLoading(item: item, blind: blind)
                        .task(id: content.digest) { await load(content) }
                }
            }
        }
        .onChange(of: workspace.manualRefreshes) { failure = false }
        .onChange(of: item) {
            text = nil
            player?.pause()
            player = nil
            videoView = nil
            poster = nil
            lease = nil
            failure = false
        }
        .onDisappear { player?.pause() }
    }

    private func load(_ content: PresentMedia) async {
        do {
            let type = BlindMetadataSanitizer.mimeType(item.mediaType)
            let preview = type.hasPrefix("text/") ? try await workspace.media?
                .preview(for: content, byteLimit: .max) : nil
            guard let media = workspace.media else { throw InboxError.invalidMedia }
            let file = try await media.lease(for: content)
            try Task.checkCancellation()
            text = preview.map { EvidenceText($0.text, item: item) }
            if type.hasPrefix("audio/") || type.hasPrefix("video/") {
                let asset = AVURLAsset(
                    url: file.url,
                    options: [AVURLAssetOverrideMIMETypeKey: type]
                )
                let player = players?.byKey[item.contentKey]
                    ?? AVPlayer(playerItem: AVPlayerItem(asset: asset))
                if type.hasPrefix("video/"), !(player.currentTime().seconds > 0) {
                    let frame = await Self.posterFrame(asset)
                    try Task.checkCancellation()
                    poster = frame
                }
                players?.byKey[item.contentKey] = player
                self.player = player
                if type.hasPrefix("video/") {
                    videoView = makeVideoView(player)
                }
            }
            lease = file
        } catch {
            if !Task.isCancelled {
                failure = true
            }
        }
    }

    private nonisolated static func posterFrame(_ asset: AVURLAsset) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            let time = CMTime(seconds: duration.seconds * 0.2, preferredTimescale: 600)
            if time > .zero, let frame = try? await generator.image(at: time) {
                return frame.image
            }
        }
        return try? await generator.image(at: .zero).image
    }

    @ViewBuilder private func evidence(_ file: URL) -> some View {
        let type = BlindMetadataSanitizer.mimeType(item.mediaType)
        if type.hasPrefix("image/"), let image = NSImage(contentsOf: file) {
            let label = blind ? "Sample" : item.accessibleDescription
            EvidencePreview(item: item, blind: blind, expanded: $expanded) {
                Image(nsImage: image).resizable().scaledToFit()
                    .opensImage(label) { expanded = true }
            } inspector: {
                InspectableImage(source: .file(file), label: label)
            }
        } else if let text {
            EvidencePreview(item: item, blind: blind, expanded: $expanded) {
                EvidenceTextView(content: text)
            } inspector: {
                ScrollView { EvidenceTextView(content: text) }
            }
        } else if let player, let current = player.currentItem {
            playback(player)
                .onReceive(current.publisher(for: \.status).receive(on: DispatchQueue.main)) {
                    guard $0 == .failed, self.player === player else { return }
                    player.pause()
                    players?.byKey[item.contentKey] = nil
                    self.player = nil
                    videoView = nil
                    lease = nil
                    failure = true
                }
        } else {
            EvidenceHeading(item: item, blind: blind)
            HStack {
                Text("Preview unavailable")
                if !blind {
                    Button("Open file") { open(file) }
                }
            }
        }
    }

    @ViewBuilder private func playback(_ player: AVPlayer) -> some View {
        if let videoView {
            EvidencePreview(item: item, blind: blind, expanded: $expanded) {
                if !expanded {
                    video(videoView, player)
                }
            } inspector: {
                video(videoView, player).onDisappear { player.pause() }
            }
        } else {
            EvidenceHeading(item: item, blind: blind)
            if blind {
                transport(player)
            } else {
                VideoPlayer(player: player).frame(minHeight: 140)
            }
        }
    }

    private func makeVideoView(_ player: AVPlayer) -> AVPlayerView {
        let view = AVPlayerView()
        if blind {
            view.controlsStyle = .none
            view.showsFullScreenToggleButton = false
            view.allowsPictureInPicturePlayback = false
            view.updatesNowPlayingInfoCenter = false
        }
        view.player = player
        view.autoresizingMask = [.width, .height]
        return view
    }

    @ViewBuilder private func video(_ view: AVPlayerView, _ player: AVPlayer) -> some View {
        if let poster {
            Button {
                self.poster = nil
                replay(player)
            } label: {
                Image(decorative: poster, scale: 1).resizable().scaledToFit()
                    .overlay {
                        Image(systemName: "play.fill").font(Appearance.question)
                            .frame(width: Appearance.thumbnail, height: Appearance.thumbnail)
                            .background(.regularMaterial, in: Circle())
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(blind ? "Play sample" : "Play \(item.displayLabel)")
        } else {
            VStack {
                EvidenceVideoView(view: view)
                if blind {
                    transport(player)
                }
            }
        }
    }

    private func transport(_ player: AVPlayer) -> some View {
        HStack {
            Button("Play") { replay(player) }
            Button("Pause") { player.pause() }
        }
    }

    private func open(_ file: URL) {
        guard let suffix = UTType(mimeType: item.mediaType)?.preferredFilenameExtension else {
            NSWorkspace.shared.open(file)
            return
        }
        let typed = FileManager.default.temporaryDirectory
            .appending(component: file.lastPathComponent)
            .appendingPathExtension(suffix)
        do {
            try? FileManager.default.removeItem(at: typed)
            try FileManager.default.copyItem(at: file, to: typed)
            NSWorkspace.shared.open(typed)
        } catch {
            lease = nil
            failure = true
        }
    }

    private func replay(_ player: AVPlayer) {
        let duration = player.currentItem?.duration ?? .invalid
        if duration.isNumeric, player.currentTime().seconds >= duration.seconds - 0.05 {
            player.seek(to: .zero)
        }
        player.play()
    }
}

private struct EvidenceVideoView: NSViewRepresentable {
    let view: AVPlayerView

    func makeNSView(context _: Context) -> NSView {
        let container = NSView()
        view.removeFromSuperview()
        view.frame = container.bounds
        container.addSubview(view)
        return container
    }

    func updateNSView(_: NSView, context _: Context) {}
}
