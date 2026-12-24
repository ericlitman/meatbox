@preconcurrency import AVFoundation
import AVKit
import Combine
@preconcurrency import ImageIO
import MeatboxCore
@preconcurrency import QuickLook
import SwiftUI

private struct AttachmentLoad: Equatable {
    let attachment: Attachment
    let attempt: Int
}

private enum AttachmentContent {
    case loading, failed, image(UIImage, URL), text(EvidenceText, Bool, URL), media(AVPlayer, URL),
         file(URL)

    var resolved: Bool {
        switch self {
        case .loading, .failed: false
        default: true
        }
    }
}

struct IOSAttachmentView: View {
    let request: DecisionRequest
    let attachment: Attachment
    let files: AttachmentStore?
    let label: String
    @Environment(\.attachmentRefreshes) private var refreshes
    @Environment(\.displayScale) private var scale
    @Environment(\.evidencePlayers) private var players
    @State private var expanded = false
    @State private var content = AttachmentContent.loading
    @State private var source: Attachment?
    @State private var status = AVPlayer.TimeControlStatus.paused
    @State private var previewURL: URL?
    @State private var retries = 0

    private var type: String {
        BlindMetadataSanitizer.mimeType(attachment.mediaType)
    }

    private var player: AVPlayer? {
        if case let .media(player, _) = content {
            return player
        }
        return nil
    }

    var body: some View {
        if attachment.isHTML {
            BriefEvidence(request: request, item: attachment, files: files)
        } else {
            ordinary
        }
    }

    private var ordinary: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case let .missing(reason) = attachment.availability {
                EvidenceHeading(item: attachment, blind: request.blinded)
                Label(
                    request.blinded ? "Missing evidence" : reason.reason,
                    systemImage: "exclamationmark.triangle"
                )
            } else {
                switch content {
                case .loading:
                    if files != nil {
                        EvidenceLoading(item: attachment, blind: request.blinded)
                    } else {
                        EvidenceHeading(item: attachment, blind: request.blinded)
                        Text("Evidence unavailable")
                    }
                case .failed:
                    EvidenceHeading(item: attachment, blind: request.blinded)
                    Label("Couldn’t load this file.", systemImage: "exclamationmark.triangle")
                    Button("Retry", systemImage: "arrow.clockwise") { retries += 1 }
                        .frame(minHeight: 44)
                case let .image(image, file):
                    let title = request.blinded ? "Sample" : attachment.accessibleDescription
                    EvidencePreview(item: attachment, blind: request.blinded, expanded: $expanded) {
                        Image(uiImage: image).resizable().scaledToFit()
                            .opensImage(title) { expanded = true }
                    } inspector: {
                        InspectableImage(source: .file(file), label: title)
                    }
                case let .text(preview, truncated, file):
                    EvidencePreview(item: attachment, blind: request.blinded, expanded: $expanded) {
                        text(preview, truncated: truncated, file: file)
                    } inspector: {
                        ScrollView { text(preview, truncated: truncated, file: file) }
                    }
                case let .media(player, _):
                    EvidenceHeading(item: attachment, blind: request.blinded)
                    media(player)
                case let .file(file):
                    EvidenceHeading(item: attachment, blind: request.blinded)
                    document(file)
                }
            }
        }
        .task(id: AttachmentLoad(attachment: attachment, attempt: refreshes + retries)) {
            await load()
        }
        .onReceive(timeControl) { status = $0 }
        .onReceive(finished) { _ in
            player?.pause()
            player?.seek(to: .zero)
        }
        .onReceive(playbackFailures) { _ in fallBack() }
        .onDisappear {
            player?.pause()
        }
        .quickLookPreview($previewURL)
    }

    private var timeControl: AnyPublisher<AVPlayer.TimeControlStatus, Never> {
        guard let player else { return Empty().eraseToAnyPublisher() }
        return player.publisher(for: \.timeControlStatus).eraseToAnyPublisher()
    }

    private var finished: AnyPublisher<Notification, Never> {
        guard let item = player?.currentItem else { return Empty().eraseToAnyPublisher() }
        return NotificationCenter.default
            .publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .eraseToAnyPublisher()
    }

    private var playbackFailures: AnyPublisher<Void, Never> {
        guard let player, let item = player.currentItem else {
            return Empty().eraseToAnyPublisher()
        }
        let itemFailed = item.publisher(for: \.status).filter { $0 == .failed }.map { _ in () }
        let playerFailed = player.publisher(for: \.status).filter { $0 == .failed }.map { _ in () }
        let interrupted = NotificationCenter.default
            .publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .map { _ in () }
        return itemFailed.merge(with: playerFailed, interrupted)
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private func fallBack() {
        guard case let .media(player, file) = content else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        players?.byKey[attachment.contentKey] = nil
        status = .paused
        content = .file(file)
    }

    private func load() async {
        if source != attachment {
            player?.pause()
            content = .loading
            status = .paused
            source = attachment
        } else if content.resolved {
            return
        }
        guard case .present = attachment.availability, let files else { return }
        content = .loading
        do {
            let typed = try await files.typedFile(for: attachment, label: label)
            let next = try await resolve(typed)
            if !Task.isCancelled {
                content = next
            }
        } catch {
            if !Task.isCancelled {
                content = .failed
            }
        }
    }

    private func resolve(_ typed: URL) async throws -> AttachmentContent {
        if type.hasPrefix("image/") {
            let edge = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.screen.bounds.size }
                .map { max($0.width, $0.height) }.max() ?? 1024
            let image = await Self.thumbnail(typed, edge: edge * scale)
            return image.map { .image(UIImage(cgImage: $0), typed) } ?? .file(typed)
        }
        if type.hasPrefix("text/") {
            return try await Self.preview(typed).map {
                .text(EvidenceText($0.text, item: attachment), $0.truncated, typed)
            } ?? .file(typed)
        }
        if type.hasPrefix("audio/") || type.hasPrefix("video/") {
            let asset = AVURLAsset(url: typed,
                                   options: [AVURLAssetOverrideMIMETypeKey: attachment.mediaType])
            guard await (try? asset.load(.isPlayable)) == true else { return .file(typed) }
            let player = players?.byKey[attachment.contentKey]
                ?? AVPlayer(playerItem: AVPlayerItem(asset: asset))
            players?.byKey[attachment.contentKey] = player
            return .media(player, typed)
        }
        return .file(typed)
    }

    nonisolated static func thumbnail(_ file: URL, edge: CGFloat) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private nonisolated static func preview(_ file: URL) async throws -> TextPreview? {
        try TextPreview(contentsOf: file)
    }

    @ViewBuilder private func text(
        _ preview: EvidenceText, truncated: Bool, file: URL
    ) -> some View {
        EvidenceTextView(content: preview)
        if truncated {
            Text("Preview shows the first \(Self.bytes(TextPreview.byteLimit))")
                .foregroundStyle(.secondary)
            ShareLink("Open full file", item: file).frame(minHeight: 44)
        }
    }

    @ViewBuilder private func media(_ player: AVPlayer) -> some View {
        let playing = status != .paused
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
        }
        .frame(minHeight: 44)
        .accessibilityLabel(playing ? "Pause \(label)" : "Play \(label)")
    }

    private func document(_ file: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(label, systemImage: "doc")
            Text("\(type) · \(Self.bytes(size))")
                .font(Appearance.metadata).monospacedDigit().foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Button("Open", systemImage: "eye") { previewURL = file }
                    .frame(minHeight: 44)
                ShareLink(item: file).frame(minHeight: 44)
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
