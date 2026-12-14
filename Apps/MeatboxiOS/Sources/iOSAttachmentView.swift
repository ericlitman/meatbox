import AVKit
import MeatboxCore
import SwiftUI

extension EnvironmentValues {
    @Entry var attachmentRefreshes = 0
}

private struct AttachmentLoad: Equatable {
    let attachment: Attachment
    let attempt: Int
}

struct IOSAttachmentView: View {
    let attachment: Attachment
    let files: AttachmentStore?
    let label: String
    @Environment(\.attachmentRefreshes) private var refreshes
    @State private var file: URL?
    @State private var preview: TextPreview?
    @State private var player: AVPlayer?
    @State private var playing = false
    @State private var failed = false
    @State private var retries = 0

    private var type: String {
        attachment.mediaType.lowercased()
    }

    var body: some View {
        Group {
            if case let .missing(reason) = attachment.availability {
                Label(reason.reason, systemImage: "exclamationmark.triangle")
            } else if failed {
                Label("Couldn’t load this file.", systemImage: "exclamationmark.triangle")
                Button("Retry", systemImage: "arrow.clockwise") { retries += 1 }
                    .frame(minHeight: 44)
            } else if let file {
                media(file)
            } else if files != nil {
                ProgressView()
            }
        }
        .task(id: AttachmentLoad(attachment: attachment, attempt: refreshes + retries)) {
            failed = false
            guard case let .present(media) = attachment.availability, let files else { return }
            do {
                let loaded = try await files.file(for: media)
                if type.hasPrefix("text/") {
                    preview = try await Self.preview(loaded)
                } else if type.hasPrefix("audio/") || type.hasPrefix("video/"), player == nil {
                    player = AVPlayer(url: loaded)
                }
                file = loaded
                failed = false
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

    private nonisolated static func preview(_ file: URL) async throws -> TextPreview? {
        try TextPreview(contentsOf: file)
    }

    @ViewBuilder private func media(_ file: URL) -> some View {
        if type.hasPrefix("image/"), let image = UIImage(contentsOfFile: file.path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .accessibilityLabel(label)
        } else if type.hasPrefix("text/"), let preview {
            Text(preview.text).textSelection(.enabled)
            if preview.truncated {
                Text("Preview shows the first \(Self.bytes(TextPreview.byteLimit))")
                    .foregroundStyle(.secondary)
                ShareLink("Open full file", item: file).frame(minHeight: 44)
            }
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
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Label(label, systemImage: "doc")
                Text("\(attachment.mediaType) · \(Self.bytes(size))")
                    .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                ShareLink("Open", item: file).frame(minHeight: 44)
            }
        }
    }

    private var size: UInt64 {
        guard case let .present(media) = attachment.availability else { return 0 }
        return media.byteSize.value
    }

    private static func bytes(_ count: some BinaryInteger) -> String {
        Int64(clamping: count).formatted(.byteCount(style: .file))
    }
}
