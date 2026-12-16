import Foundation

public struct ReplyAttachment: Codable, Equatable, Sendable {
    public static let maxBytes: Int64 = 100 * 1024 * 1024
    public let digest: ContentDigest
    public let filename: String
    public let mediaType: String
    public let byteSize: Int64

    public var isValid: Bool {
        func clean(_ value: String) -> Bool {
            let scalars = value.unicodeScalars
            return scalars.first?.properties.isWhitespace == false
                && scalars.last?.properties.isWhitespace == false
                && !scalars.contains { $0.properties.generalCategory == .control }
        }
        return clean(filename) && filename != "." && filename != ".."
            && !filename.unicodeScalars.contains { $0 == "/" || $0 == "\\" }
            && clean(mediaType) && (0 ... Self.maxBytes).contains(byteSize)
    }

    func media() throws -> PresentMedia {
        guard isValid else { throw InboxError.invalidMedia }
        return PresentMedia(digest: digest, byteSize: MediaCount(bytes: byteSize))
    }
}

private extension MediaCount {
    init(bytes: Int64) {
        value = UInt64(bytes)
    }
}

extension KeyedEncodingContainer {
    mutating func encodeIfPresent(_ value: [ReplyAttachment]?, forKey key: Key) throws {
        if let value, !value.isEmpty {
            try encode(value, forKey: key)
        }
    }
}

public extension AnswerPayload {
    var replyAttachments: [ReplyAttachment] {
        switch self {
        case let .choice(value): value.attachments ?? []
        case let .response(value): value.attachments ?? []
        default: []
        }
    }
}

public extension DraftDocument {
    private static let filesKey = "reply:attachments"
    private static let filesDigest = ContentDigest(hashing: "meatbox.reply.attachments.v1")

    var replyAttachments: [ReplyAttachment] {
        get {
            payload([ReplyAttachment].self, item: Self.filesKey, digest: Self.filesDigest) ?? []
        }
        set {
            if newValue.isEmpty {
                items.removeAll {
                    $0.itemId.sameBytes(Self.filesKey) && $0.attachmentDigest == Self.filesDigest
                }
            } else {
                edit(Self.filesKey, digest: Self.filesDigest) { $0.encode(newValue) }
            }
        }
    }
}
