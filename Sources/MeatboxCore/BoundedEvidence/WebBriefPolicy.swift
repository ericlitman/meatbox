import CryptoKit
import Foundation

public struct WebBriefPolicy: Hashable, Sendable {
    public static let scheme = "meatbox-brief"
    public static let channel = "meatboxContext"
    public enum Mode: Equatable, Sendable {
        case declared(WebBriefMetadata)
        case legacyStatic
    }

    public struct Resource: Equatable, Sendable {
        public let data: Data
        public let headers: [String: String]
    }

    private static func contentSecurityPolicy(_ mode: Mode) -> String {
        let scripts = mode == .legacyStatic ? "'none'" : "'unsafe-inline' meatbox-brief:"
        return "default-src 'none'; img-src meatbox-brief: https:; "
            + "style-src 'unsafe-inline' meatbox-brief:; "
            + "script-src \(scripts); connect-src 'none'; "
            + "form-action 'none'; base-uri 'none'; frame-ancestors 'none'"
    }

    public static let rules = """
    [
      {"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
      {
        "trigger":{"url-filter":"^https://","resource-type":["image"]},
        "action":{"type":"ignore-previous-rules"}
      },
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

    /// WebKit can leave a large image unpainted when it decodes it asynchronously, and it draws a
    /// full-width image that failed to load as a tall square.
    public static let imageRendering = """
    new MutationObserver(() => {
      for (const image of document.querySelectorAll('img:not([decoding="sync"])')) {
        image.decoding = 'sync';
      }
    }).observe(document, { childList: true, subtree: true });
    document.addEventListener('error', ({ target: image }) => {
      if (!(image instanceof HTMLImageElement) || !image.hasAttribute('src')) return;
      const { display } = image.style;
      image.removeAttribute('srcset');
      image.removeAttribute('src');
      image.style.display = 'none';
      image.offsetHeight;
      image.style.display = display;
    }, true);
    """

    public let url: URL
    public let html: Data
    private let images: [URL: Resource]
    public let mode: Mode
    public var metadata: WebBriefMetadata? {
        guard case let .declared(value) = mode else { return nil }
        return value
    }

    public let validator: WebBridgeProposalValidator?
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
        guard declared <= byteLimit else { throw Failure.tooLarge }
        try self.init(request: request, attachmentId: attachmentId,
                      html: Self.read(file, byteLimit: byteLimit))
    }

    static func read(_ file: URL, byteLimit: UInt64) throws -> Data {
        let stored = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(UInt64.init)
        guard stored ?? .max <= byteLimit else { throw Failure.tooLarge }
        return try Data(contentsOf: file)
    }

    public init(request: DecisionRequest, attachmentId: AttachmentId, html: Data) throws {
        let attachments = request.evidence.attachments
        guard Set(attachments.map(\.id)).count == attachments.count,
              let brief = attachments.first(where: { $0.id == attachmentId }),
              !request.blinded || brief.blindSafe,
              case let .present(media) = brief.availability,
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
        let response = try BriefImages(html: html, url: url)
        self.html = response.html
        images = response.images
        mode = brief.webBrief.map(Mode.declared) ?? .legacyStatic
        requestId = request.identity.requestId
        revision = request.revision.revision
        account = request.authority.recipientId
        digest = media.digest
        headers = [
            "Content-Type": charset.map { "text/html; charset=\($0)" } ?? "text/html",
            "Content-Security-Policy": Self.contentSecurityPolicy(mode),
        ]
        guard case let .declared(metadata) = mode else {
            validator = nil
            return
        }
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

    public func resource(for candidate: URL?) -> Resource? {
        guard let candidate else { return nil }
        if allows(candidate) {
            return Resource(data: html, headers: headers)
        }
        return images[candidate]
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
