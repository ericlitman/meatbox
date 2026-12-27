import Foundation

public struct MediaPlaybackState: Equatable, Sendable {
    public static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]
    public private(set) var isPlaying = false
    public private(set) var selectedRate: Float = 1
    public private(set) var playheadMs: Int64
    public var durationMs: Int64?
    public private(set) var moved = false

    public init(playheadMs: Int64 = 0, rate: Float = 1) {
        self.playheadMs = max(0, playheadMs)
        selectRate(rate)
    }

    public mutating func play() {
        isPlaying = true
        moved = true
    }

    public mutating func pause() {
        isPlaying = false
    }

    public mutating func selectRate(_ rate: Float) {
        if Self.rates.contains(rate) {
            selectedRate = rate
        }
    }

    public mutating func seek(to time: Int64) {
        playheadMs = max(0, min(durationMs ?? .max, time))
    }

    public mutating func scrub(to time: Int64) {
        seek(to: time)
        moved = true
    }

    public mutating func skip(forward: Bool) {
        seek(to: forward ? min(playheadMs, .max - 10000) + 10000 : playheadMs - 10000)
        moved = true
    }

    public mutating func saved() {
        moved = isPlaying
    }
}

public enum VideoGeometry {
    public static let fallbackAspectRatio: CGFloat = 16 / 9

    public static func aspectRatio(
        naturalSize: CGSize, preferredTransform: CGAffineTransform
    ) -> CGFloat {
        guard naturalSize.width > 0, naturalSize.height > 0 else { return fallbackAspectRatio }
        let shown = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let ratio = shown.width / shown.height
        return ratio.isFinite && ratio > 0 ? ratio : fallbackAspectRatio
    }
}

extension MediaCount {
    init(milliseconds: Int64) {
        value = UInt64(max(0, milliseconds))
    }
}

public struct PlayheadAnchor: Equatable, Sendable {
    public let itemId: String
    public let attachmentDigest: ContentDigest
    public let playheadMs: MediaCount?
    public let point: NormalizedPoint?

    public init(item: StudyItem, playheadMs: Int64? = nil, point: NormalizedPoint? = nil) {
        itemId = item.id
        attachmentDigest = item.attachmentDigest
        self.playheadMs = playheadMs.map(MediaCount.init(milliseconds:))
        self.point = point
    }
}

public struct SampleTranscript: Equatable, Sendable {
    public let attachment: Attachment
    public let media: PresentMedia
}

public struct Sample: Equatable, Sendable {
    public let attachmentId: AttachmentId
    public let media: PresentMedia
    public let mediaType: String
    public let peaks: [UInt8]?
    public let transcript: SampleTranscript?
    public let blind: Bool

    public internal(set) var brief: Attachment?

    public enum Presentation: Sendable {
        case brief, text, image, playback
    }

    public var presentation: Presentation {
        let type = BlindMetadataSanitizer.mimeType(mediaType)
        if type == "text/html" {
            return .brief
        }
        if type.hasPrefix("text/") {
            return .text
        }
        return type.hasPrefix("image/") ? .image : .playback
    }
}

public extension DecisionRequest {
    func sample(for item: StudyItem) -> Sample? {
        let blind = blinded
        guard let attachment = item.attachment(in: evidence, blind: blind),
              case let .present(media) = attachment.availability else { return nil }
        let text = attachment.transcriptAttachmentId.flatMap { id in
            evidence.attachments.first { $0.id == id && (!blind || $0.blindSafe) }
        }
        var transcript: SampleTranscript?
        if let text, case let .present(source) = text.availability {
            transcript = SampleTranscript(attachment: text, media: source)
        }
        return Sample(attachmentId: attachment.id, media: media, mediaType: attachment.mediaType,
                      peaks: attachment.peaks, transcript: transcript, blind: blind,
                      brief: attachment.isHTML ? attachment : nil)
    }
}
