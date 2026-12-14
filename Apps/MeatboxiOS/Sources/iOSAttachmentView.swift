import AVKit
import MeatboxCore
import SwiftUI

struct IOSAttachmentView: View {
    let attachment: Attachment
    let files: AttachmentStore?
    let label: String
    @State private var file: URL?
    @State private var player: AVPlayer?
    @State private var playing = false
    @State private var failed = false

    private var type: String {
        attachment.mediaType.lowercased()
    }

    var body: some View {
        Group {
            if case let .missing(reason) = attachment.availability {
                Label(reason.reason, systemImage: "exclamationmark.triangle")
            } else if failed {
                Label("Couldn’t load this file.", systemImage: "exclamationmark.triangle")
            } else if let file {
                media(file)
            } else if files != nil {
                ProgressView()
            }
        }
        .task(id: attachment) {
            guard case let .present(media) = attachment.availability, let files else { return }
            do {
                let loaded = try await files.file(for: media)
                if type.hasPrefix("audio/") || type.hasPrefix("video/") {
                    player = AVPlayer(url: loaded)
                }
                file = loaded
            } catch {
                failed = !Task.isCancelled
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVPlayerItem.didPlayToEndTimeNotification, object: player?.currentItem
        )) { _ in
            player?.seek(to: .zero)
            playing = false
        }
        .onDisappear {
            player?.pause()
            playing = false
        }
    }

    @ViewBuilder private func media(_ file: URL) -> some View {
        if type.hasPrefix("image/"), let image = UIImage(contentsOfFile: file.path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .accessibilityLabel(label)
        } else if type.hasPrefix("text/") {
            Text((try? String(contentsOf: file, encoding: .utf8)) ?? "").textSelection(.enabled)
        } else if let player {
            if type.hasPrefix("video/") {
                VideoPlayer(player: player)
                    .aspectRatio(16 / 9, contentMode: .fit)
            }
            Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                if playing {
                    player.pause()
                } else {
                    player.play()
                }
                playing.toggle()
            }
            .frame(minHeight: 44)
            .accessibilityLabel(playing ? "Pause \(label)" : "Play \(label)")
        }
    }
}
