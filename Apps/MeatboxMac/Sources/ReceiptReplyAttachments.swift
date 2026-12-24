import AVFoundation
import ImageIO
import MeatboxCore
import QuickLook
import SwiftUI

struct ReplyFileLabel: View {
    let file: ReplyAttachment
    let files: AttachmentStore?
    var drafts: DraftFileStore?
    var requestId: RequestId?
    var state: ReplyFileState?
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var scale
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady
    @State private var verified: URL?
    @State private var thumbnail: CGImage?
    @State private var preview: URL?
    @State private var opensAsImage = false
    @State private var expanded = false
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        HStack(spacing: 8) {
            if let verified {
                Button {
                    if opensAsImage {
                        expanded = true
                    } else {
                        preview = verified
                    }
                } label: { summary }
                    .buttonStyle(.plain)
                    .transformEnvironment(\.isEnabled) { $0 = $0 || opensAsImage }
                    .quickLookPreview($preview)
                    .evidenceInspector(isPresented: $expanded, title: file.filename) {
                        InspectableImage(source: .file(verified), label: file.filename)
                    }
                if drafts == nil {
                    ShareLink(item: verified) {
                        Image(systemName: "square.and.arrow.up")
                            .frame(minWidth: Appearance.target, minHeight: Appearance.target)
                    }
                    .buttonStyle(ReaderButton(row: true))
                    .accessibilityLabel("Share \(file.filename)")
                }
            } else {
                summary
                if failed {
                    Button("Retry") { retry += 1 }.buttonStyle(ReaderButton(link: true))
                }
            }
        }
        .frame(minHeight: Appearance.thumbnail)
        .task(id: heavyAttachmentsReady ? retry : -1) {
            guard heavyAttachmentsReady else { return }
            await load()
        }
    }

    private var summary: some View {
        HStack(spacing: 8) {
            Group {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: scale).resizable().scaledToFill()
                } else {
                    Image(systemName: symbol).font(.title3).foregroundStyle(palette.detail)
                }
            }
            .frame(width: Appearance.mark, height: Appearance.mark)
            .clipShape(.rect(cornerRadius: Appearance.radius))
            .overlay {
                if thumbnail != nil {
                    RoundedRectangle(cornerRadius: Appearance.radius)
                        .strokeBorder(palette.separator, lineWidth: 0.5)
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: file.filename).lineLimit(1).truncationMode(.middle)
                    .font(Appearance.section).foregroundStyle(palette.text)
                Text(verbatim: caption).font(Appearance.metadata).foregroundStyle(palette.detail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: Appearance.target).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        if file.mediaType.hasPrefix("video/") {
            return "film"
        }
        if file.mediaType.hasPrefix("image/") {
            return "photo"
        }
        return "doc"
    }

    private var caption: String {
        if failed {
            return drafts == nil ? "Download failed" : "Unavailable on this device"
        }
        if verified == nil {
            return "Checking file…"
        }
        let suffix = (file.filename as NSString).pathExtension.uppercased()
        let size = ByteCountFormatter.string(fromByteCount: file.byteSize, countStyle: .file)
        return "\(suffix.isEmpty ? "File" : suffix) · \(size)"
    }

    private func load() async {
        failed = false
        do {
            let url: URL
            if let drafts, let requestId, let local = try? await Task.detached(operation: {
                try drafts.replyPreview(file, for: requestId)
            }).value {
                url = local
            } else if let files {
                url = try await files.typedFile(for: file)
            } else {
                throw InboxError.invalidMedia
            }
            try Task.checkCancellation()
            opensAsImage = Self.decodes(url, type: file.mediaType)
            verified = url
            state?.available.insert(file.digest)
            let side = Int(Appearance.mark * scale)
            thumbnail = await Self.image(url, type: file.mediaType, side: side)
        } catch {
            guard !Task.isCancelled else { return }
            failed = true
            state?.available.remove(file.digest)
        }
    }

    private static func decodes(_ url: URL, type: String) -> Bool {
        guard BlindMetadataSanitizer.mimeType(type).hasPrefix("image/") else { return false }
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        if let source, CGImageSourceGetCount(source) > 0 {
            return true
        }
        #if os(macOS)
            return NSImage(contentsOf: url) != nil
        #else
            return false
        #endif
    }

    private nonisolated static func image(_ url: URL, type: String, side: Int) async -> CGImage? {
        if type.hasPrefix("video/") {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: side, height: side)
            return try? await generator.image(at: .zero).image
        }
        guard type.hasPrefix("image/"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
