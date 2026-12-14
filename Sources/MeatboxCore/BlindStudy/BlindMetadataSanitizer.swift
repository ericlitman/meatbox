import Foundation

public enum BlindMetadataSanitizer {
    public static func label(
        for item: StudyItem,
        blind: Bool,
        index: Int,
        set: Int? = nil
    ) -> String {
        guard blind else { return item.displayLabel }
        var number = index + 1
        var letters = ""
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        while number > 0 {
            number -= 1
            letters.insert(alphabet[number % alphabet.count], at: letters.startIndex)
            number /= alphabet.count
        }
        let group = set.map { "Set \($0) · " } ?? ""
        return "Blind Study · \(group)Sample \(letters)"
    }

    public static func mimeType(_ raw: String) -> String {
        raw.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func fileExtension(for type: String) -> String? {
        switch mimeType(type) {
        case "audio/mp4", "audio/m4a", "audio/x-m4a": "m4a"
        case "audio/mpeg", "audio/mp3": "mp3"
        case "audio/wav", "audio/wave", "audio/x-wav": "wav"
        case "audio/aac", "audio/x-aac": "aac"
        case "audio/flac", "audio/x-flac": "flac"
        case "audio/aiff", "audio/x-aiff": "aiff"
        case "video/mp4": "mp4"
        case "video/quicktime": "mov"
        case "video/x-m4v": "m4v"
        default: nil
        }
    }

    public static func playbackFile(
        _ source: URL,
        media: PresentMedia,
        extension suffix: String,
        blind: Bool
    ) throws -> URL {
        guard suffix.wholeMatch(of: /[a-zA-Z0-9]+/) != nil else { throw InboxError.invalidMedia }
        let folder = source.deletingLastPathComponent().deletingLastPathComponent()
            .appending(component: "playback")
        let target = folder.appending(component: UUID().uuidString)
            .appendingPathExtension(suffix.lowercased())
        try AttachmentStore.verify(source, media: media)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if blind {
            try EmbeddedMetadata.strip(source, to: target, format: suffix.lowercased())
        } else {
            try FileManager.default.linkItem(at: source, to: target)
        }
        return target
    }
}

public extension StudyItem {
    init?(choice: Choice, attachment: Attachment) {
        guard choice.attachmentIds.contains(attachment.id),
              case let .present(media) = attachment.availability else { return nil }
        self.init(id: choice.id, displayLabel: choice.label, attachmentId: attachment.id,
                  attachmentDigest: media.digest)
    }

    func attachment(in evidence: Evidence, blind: Bool) -> Attachment? {
        evidence.attachments.first {
            guard $0.id == attachmentId, !blind || $0.blindSafe,
                  case let .present(media) = $0.availability else { return false }
            return media.digest == attachmentDigest
        }
    }
}
