import CryptoKit
import Foundation

public struct WebBriefPolicy: Hashable, Sendable {
    public static let scheme = "meatbox-brief"
    public static let channel = "meatboxContext"
    public static let contentSecurityPolicy = "default-src 'none'; img-src meatbox-brief:; "
        + "style-src 'unsafe-inline' meatbox-brief:; "
        + "script-src 'unsafe-inline' meatbox-brief:; connect-src 'none'; "
        + "form-action 'none'; base-uri 'none'; frame-ancestors 'none'"
    public static let rules = """
    [
      {"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^file://"},"action":{"type":"block"}}
    ]
    """
    public static let networkLockdown = """
    for (const [target, names] of [
      [window, ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel"]],
      [Navigator.prototype, ["mediaDevices", "sendBeacon"]],
    ]) {
      for (const name of names) {
        Object.defineProperty(target, name, {
          value: undefined, writable: false, configurable: false,
        });
      }
    }
    """

    public let url: URL
    public let html: Data
    public let metadata: WebBriefMetadata
    public let validator: WebBridgeProposalValidator
    public let requestId: RequestId
    public let revision: UInt32
    public let account: AccountId
    public let digest: ContentDigest
    public let headers: [String: String]

    public init(request: DecisionRequest, attachmentId: AttachmentId, html: Data) throws {
        let attachments = request.evidence.attachments
        guard Set(attachments.map(\.id)).count == attachments.count,
              let brief = attachments.first(where: { $0.id == attachmentId }),
              let charset = HTMLMediaType.charset(brief.mediaType),
              !request.blinded || brief.blindSafe,
              let metadata = brief.webBrief, case let .present(media) = brief.availability,
              media.byteSize.value == html.count,
              media.digest.stringValue == "sha256:" + SHA256.hash(data: html).hex,
              ![".", ".."].contains(attachmentId.stringValue),
              let segment = attachmentId.stringValue.addingPercentEncoding(
                  withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))
              ),
              let url = URL(string: "meatbox-brief://rev-\(request.revision.revision)/\(segment)")
        else { throw InboxError.invalidMedia }
        self.url = url
        self.html = html
        self.metadata = metadata
        requestId = request.identity.requestId
        revision = request.revision.revision
        account = request.authority.recipientId
        digest = media.digest
        headers = [
            "Content-Type": "text/html; charset=\(charset)",
            "Content-Security-Policy": Self.contentSecurityPolicy,
        ]
        validator = WebBridgeProposalValidator(
            allowedFocusIds: metadata.allowedFocusIds,
            attachmentIds: attachments.compactMap {
                guard case .present = $0.availability, !request.blinded || $0.blindSafe
                else { return nil }
                return $0.id
            }
        )
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(digest)
        hasher.combine(requestId)
        hasher.combine(account)
    }

    public func allows(_ candidate: URL?) -> Bool {
        candidate?.scheme == Self.scheme && candidate?.host == "rev-\(revision)" && candidate == url
    }

    public func needsDesktop(availableWidth: Double) -> Bool {
        metadata.desktopPreferred || Double(metadata.minimumWidthPt ?? 0) > availableWidth
    }
}

private struct HTMLMediaType {
    private let bytes: [UInt8]
    private var index = 0

    private init(_ mediaType: String) {
        bytes = Array(mediaType.utf8)
    }

    static func charset(_ mediaType: String) -> String? {
        var scanner = HTMLMediaType(mediaType)
        return scanner.charset()
    }

    private mutating func charset() -> String? {
        index = bytes.firstIndex(of: UInt8(ascii: ";")) ?? bytes.count
        guard let essence = String(bytes: bytes[..<index], encoding: .utf8),
              essence.trimmingCharacters(in: .whitespaces).lowercased() == "text/html"
        else { return nil }
        var charset: String?
        while index < bytes.count {
            index += 1
            skipWhitespace()
            guard index < bytes.count, bytes[index] != UInt8(ascii: ";") else { continue }
            guard case let (name, value)? = parameter() else { return nil }
            guard name.lowercased() == "charset" else { continue }
            guard charset == nil, Self.isToken(value) else { return nil }
            charset = value
        }
        return charset ?? "utf-8"
    }

    private mutating func parameter() -> (String, String)? {
        let name = token()
        guard Self.isToken(name), index < bytes.count, bytes[index] == UInt8(ascii: "=")
        else { return nil }
        index += 1
        let quoted = index < bytes.count && bytes[index] == UInt8(ascii: "\"")
        guard let value = quoted ? quotedString() : token() else { return nil }
        skipWhitespace()
        guard index == bytes.count || bytes[index] == UInt8(ascii: ";") else { return nil }
        return (name, value)
    }

    private mutating func token() -> String {
        let start = index
        while index < bytes.count, Self.isTokenByte(bytes[index]) {
            index += 1
        }
        return String(bytes: bytes[start ..< index], encoding: .ascii) ?? ""
    }

    private mutating func quotedString() -> String? {
        var value: [UInt8] = []
        index += 1
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == UInt8(ascii: "\"") {
                return String(bytes: value, encoding: .utf8)
            }
            if byte == UInt8(ascii: "\\") {
                guard index < bytes.count else { return nil }
                value.append(bytes[index])
                index += 1
            } else {
                value.append(byte)
            }
        }
        return nil
    }

    private mutating func skipWhitespace() {
        while index < bytes.count, bytes[index] == UInt8(ascii: " ") || bytes[index] == 9 {
            index += 1
        }
    }

    private static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy(isTokenByte)
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"), UInt8(ascii: "A") ... UInt8(ascii: "Z"),
             UInt8(ascii: "a") ... UInt8(ascii: "z"):
            true
        default:
            "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }
}
