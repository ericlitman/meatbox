import CryptoKit
import Foundation

public struct WebBriefPolicy: Hashable, Sendable {
    public static let scheme = "meatbox-brief"
    public static let channel = "meatboxContext"
    public static let headers = [
        "Content-Type": "text/html; charset=utf-8",
        "Content-Security-Policy": "default-src 'none'; img-src meatbox-brief:; "
            + "style-src 'unsafe-inline' meatbox-brief:; "
            + "script-src 'unsafe-inline' meatbox-brief:; connect-src 'none'; "
            + "form-action 'none'; base-uri 'none'; frame-ancestors 'none'",
    ]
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

    public init(request: DecisionRequest, attachmentId: AttachmentId, html: Data) throws {
        let attachments = request.evidence.attachments
        guard Set(attachments.map(\.id)).count == attachments.count,
              let brief = attachments.first(where: { $0.id == attachmentId }),
              brief.mediaType.split(separator: ";").first?.lowercased() == "text/html",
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
