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
