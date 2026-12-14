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

    public static let mobileByteLimit: UInt64 = 8 << 20

    public enum Failure: Error {
        case tooLarge
    }

    public init(
        request: DecisionRequest, attachmentId: AttachmentId, file: URL,
        byteLimit: UInt64 = .max
    ) throws {
        let brief = request.evidence.attachments.first { $0.id == attachmentId }
        let declared: UInt64 = if case let .present(media) = brief?.availability {
            media.byteSize.value
        } else {
            0
        }
        let stored = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(UInt64.init)
        guard declared <= byteLimit, stored ?? .max <= byteLimit else { throw Failure.tooLarge }
        try self.init(request: request, attachmentId: attachmentId, html: Data(contentsOf: file))
    }

    public init(request: DecisionRequest, attachmentId: AttachmentId, html: Data) throws {
        let attachments = request.evidence.attachments
        guard Set(attachments.map(\.id)).count == attachments.count,
              let brief = attachments.first(where: { $0.id == attachmentId }),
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
        let charset = try Self.charset(of: brief.mediaType)
        self.url = url
        self.html = html
        self.metadata = metadata
        requestId = request.identity.requestId
        revision = request.revision.revision
        account = request.authority.recipientId
        digest = media.digest
        headers = [
            "Content-Type": charset.map { "text/html; charset=\($0)" } ?? "text/html",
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

    private static func charset(of mediaType: String) throws -> String? {
        let tokenPattern = #"[!#$%&'*+\-.^_`|~0-9A-Za-z]+"#
        let token = try Regex(tokenPattern)
        let parameter = try Regex(#"[ \t]*;[ \t]*(?:("# + tokenPattern + #")=("# + tokenPattern
            + #"|"(?:[^"\\]|\\[\s\S])*")[ \t]*)?"#).matchingSemantics(.unicodeScalar)
        let quotedPair = try Regex(#"\\([\s\S])"#).matchingSemantics(.unicodeScalar)
        let essenceEnd = mediaType.firstIndex(of: ";") ?? mediaType.endIndex
        guard mediaType[..<essenceEnd].trimmingCharacters(in: .whitespaces)
            .lowercased() == "text/html"
        else { throw InboxError.invalidMedia }
        var charset: String?
        var rest = mediaType[essenceEnd...]
        while !rest.isEmpty {
            guard let match = try parameter.prefixMatch(in: rest) else {
                throw InboxError.invalidMedia
            }
            rest = rest[match.range.upperBound...]
            guard let name = match.output[1].substring, name.lowercased() == "charset",
                  let raw = match.output[2].substring
            else { continue }
            let value = raw.hasPrefix("\"")
                ? raw.dropFirst().dropLast().replacing(quotedPair) { $0.output[1].substring ?? "" }
                : raw
            guard charset == nil, value.wholeMatch(of: token) != nil else {
                throw InboxError.invalidMedia
            }
            charset = String(value)
        }
        return charset
    }
}
