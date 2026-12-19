import AVKit
import MeatboxCore
import SwiftUI
import UniformTypeIdentifiers

struct MacEvidenceView: View {
    let request: DecisionRequest
    let item: Attachment
    let workspace: MacWorkspace
    private var blind: Bool {
        request.blinded
    }

    @State private var expanded = false
    @State private var text: String?
    @State private var file: URL?
    @State private var failure = false
    @State private var player: AVPlayer?

    var body: some View {
        if item.isHTML {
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
                    Text("As of \(date.local)").font(Appearance.metadata).monospacedDigit()
                }
            }
            switch item.availability {
            case let .missing(reason):
                EvidenceHeading(item: item, blind: blind)
                Label(
                    blind ? "Missing evidence" : reason.reason,
                    systemImage: "exclamationmark.triangle"
                )
            case let .present(content):
                if let file {
                    evidence(file)
                } else if failure || workspace.media == nil {
                    EvidenceHeading(item: item, blind: blind)
                    Label("Evidence unavailable", systemImage: "exclamationmark.triangle")
                    Button("Retry") { failure = false }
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
            file = nil
            failure = false
        }
        .onDisappear { player?.pause() }
    }

    private func load(_ content: PresentMedia) async {
        do {
            let type = BlindMetadataSanitizer.mimeType(item.mediaType)
            let preview = type.hasPrefix("text/") ? try await workspace.media?
                .preview(for: content, byteLimit: .max) : nil
            let location = try await workspace.media?.file(for: content)
            try Task.checkCancellation()
            text = preview?.text
            if let location, type.hasPrefix("audio/") || type.hasPrefix("video/") {
                player = AVPlayer(url: location)
            }
            file = location
        } catch {
            if !Task.isCancelled {
                failure = true
            }
        }
    }

    @ViewBuilder private func evidence(_ file: URL) -> some View {
        if item.mediaType.hasPrefix("image/"), let image = NSImage(contentsOf: file) {
            let label = blind ? "Sample" : item.accessibleDescription
            EvidencePreview(item: item, blind: blind, expanded: $expanded) {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel(label)
            } inspector: {
                InspectableImage(image: Image(nsImage: image), label: label)
            }
        } else if let text {
            EvidencePreview(item: item, blind: blind, expanded: $expanded) {
                ScrollView { Text(verbatim: text).readingText().padding(12) }
            } inspector: {
                ScrollView { Text(verbatim: text).readingText() }
            }
        } else if let player {
            EvidenceHeading(item: item, blind: blind)
            if blind {
                if item.mediaType.hasPrefix("video/") {
                    BlindVideoView(player: player).frame(minHeight: 140)
                }
                HStack {
                    Button("Play") { replay(player) }
                    Button("Pause") { player.pause() }
                }
            } else {
                VideoPlayer(player: player).frame(minHeight: 140)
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
            self.file = nil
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

private struct BlindVideoView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context _: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = false
        view.updatesNowPlayingInfoCenter = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context _: Context) {
        view.player = player
    }
}
