import CryptoKit
import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private func brief(
    _ html: Data, desktop: Bool = false, replacement: Data? = nil, base: Int = 0,
    declared: Bool = true, blindSafe: Bool = false, photos: [String: Bool] = [:],
    mediaType: String = "text/html"
) throws -> WebBriefPolicy {
    let digest = "sha256:" + SHA256.hash(data: html).hex
    let attachment: JSONValue = .object([
        "id": .string("brief"), "mediaType": .string(mediaType),
        "accessibleDescription": .string("Synthetic report"), "blindSafe": .bool(blindSafe),
        "availability": .object([
            "kind": .string("present"), "digest": .string(digest),
            "byteSize": .number(Decimal(html.count)),
        ]),
        "webBrief": declared ? .object([
            "allowedFocusIds": .array([.string("chart")]), "desktopPreferred": .bool(desktop),
            "minimumWidthPt": .number(600), "mobileSummary": .string("Chart summary"),
        ]) : .null,
    ])
    let others: [JSONValue] = photos.sorted { $0.key < $1.key }.map { id, safe in
        .object([
            "id": .string(id), "mediaType": .string("image/png"),
            "accessibleDescription": .string("Synthetic photo"), "blindSafe": .bool(safe),
            "availability": .object([
                "kind": .string("present"), "digest": .string(digest),
                "byteSize": .number(Decimal(html.count)),
            ]),
        ])
    }
    let request = try altered(mixedRequests()[base], field: "evidence", key: "attachments",
                              value: .array([attachment] + others))
    return try WebBriefPolicy(
        request: request,
        attachmentId: AttachmentId("brief"),
        html: replacement ?? html
    )
}

@Test func verifiedOriginAndDesktopHandoff() throws {
    let html = Data("<h1>Report</h1>".utf8)
    let policy = try brief(html)
    #expect(throws: InboxError.self) { try brief(html, replacement: Data("<h1>Edited</h1>".utf8)) }
    #expect(policy.allows(URL(string: "meatbox-brief://rev-1/brief")))
    let denied = ["https://example.invalid", "javascript:alert(1)", "file:///brief",
                  "data:text/plain,hello", "meatbox-brief://rev-2/brief",
                  "meatbox-brief://rev-1/other", "meatbox-brief://rev-1/brief?x=1"]
    for url in denied {
        #expect(!policy.allows(URL(string: url)))
    }
    #expect(policy.needsDesktop(availableWidth: 375))
    #expect(!policy.needsDesktop(availableWidth: 600))
    #expect(try brief(html, desktop: true).needsDesktop(availableWidth: 1024))
    #expect(policy.metadata?.mobileSummary == "Chart summary")
    #expect(policy.headers["Content-Security-Policy"]?.contains("connect-src 'none'") == true)
    #expect(policy.headers["Content-Type"] == "text/html")
    #expect(try JSONSerialization.jsonObject(with: Data(WebBriefPolicy.rules.utf8)) is [Any])
}

@Test func blindedStudiesRequireBlindSafeBrief() throws {
    let html = Data("<h1>Report</h1>".utf8)
    #expect(throws: InboxError.invalidMedia) { try brief(html, base: 5) }
    #expect(throws: Never.self) { try brief(html, base: 5, blindSafe: true) }
}

@Test func blindedPinsOnlyTargetBlindSafeAttachments() throws {
    let html = Data("<h1>Report</h1>".utf8)
    let photos = ["safe": true, "unsafe": false]
    let blinded = try #require(brief(html, base: 5, blindSafe: true, photos: photos).validator)
    let open = try #require(brief(html, photos: photos).validator)
    let point: [String: Any] = ["x": 0.5, "y": 0.5]
    for (id, allowed) in [("brief", true), ("safe", true), ("unsafe", false)] {
        let pin: [String: Any] = ["kind": "proposePinLabel", "attachmentId": id,
                                  "point": point, "label": "Peak"]
        #expect((blinded.validate(pin) != nil) == allowed)
        #expect(open.validate(pin) != nil)
    }
}

@Test func contextOnly() throws {
    let validator = try #require(brief(Data()).validator)
    let focus = ["kind": "proposeFocus", "focusId": "chart"]
    #expect(validator.validate(focus) == .focus("chart"))
    var pin: [String: Any] = ["kind": "proposePinLabel", "attachmentId": "brief",
                              "point": ["x": 0.25, "y": 1], "label": "Peak"]
    let expected = try WebBridgeProposal.pinLabel(AttachmentId("brief"),
                                                  NormalizedPoint(x: 0.25, y: 1), "Peak")
    #expect(validator.validate(pin) == expected)
    pin["attachmentId"] = "stale"
    #expect(validator.validate(pin) == nil)
    pin["attachmentId"] = "brief"
    let invalid = [["x": 0, "y": -1], ["x": 1.01, "y": 0], ["x": true, "y": false],
                   ["x": 0, "y": 0, "approve": 1], ["x": Double.nan, "y": 0]] as [Any]
    for point in invalid {
        pin["point"] = point
        #expect(validator.validate(pin) == nil)
    }
    #expect(validator
        .validate(["kind": "proposeFocus", "focusId": "chart", "submit": "yes"]) == nil)
}

@Test func rejectBridgeMutations() throws {
    let validator = try #require(brief(Data()).validator)
    let samples = Gen.tuple(.int(in: 1 ... 9999), .string(charset: .unicode))
    try checkProperty(samples, seed: 19) { check, sample in
        for kind in ["submit", "approve", "setChoice", "mutateOptions", sample.1] {
            try check.assert(validator.validate(["kind": kind, "payload": sample.1]) == nil)
        }
        let focus = ["kind": "proposeFocus", "focusId": "unknown-" + sample.1]
        try check.assert(validator.validate(focus) == nil)
        let pin: [String: Any] = ["kind": "proposePinLabel", "attachmentId": "brief",
                                  "point": ["x": -sample.0, "y": 1], "label": sample.1]
        try check.assert(validator.validate(pin) == nil)
    }
}

@Test func briefMediaTypeCarriesValidatedCharset() throws {
    let html = Data("<h1>Report</h1>".utf8)
    let accepted = [
        "text/html ; charset=utf-8": "text/html; charset=utf-8",
        "TEXT/HTML;Charset=\"windows-1252\"": "text/html; charset=windows-1252",
        "text/html; charset=windows-1252": "text/html; charset=windows-1252",
        "text/html; charset=\"windows\\-1252\"": "text/html; charset=windows-1252",
        "text/html; level=\"1;2\"": "text/html",
        " text/html": "text/html",
        "text/html": "text/html",
    ]
    let csp = try brief(html).headers["Content-Security-Policy"]
    for (mediaType, contentType) in accepted {
        let policy = try brief(html, mediaType: mediaType)
        #expect(policy.headers["Content-Type"] == contentType)
        #expect(policy.headers["Content-Security-Policy"] == csp)
    }
    let rejected = [
        "text/html; charset=\"utf-8;x=y\"", "text/html; charset=utf-8; charset=utf-8",
        "text/html; charset=", "text/html; charset=\"\"", "text/html; charset=\"utf 8\"",
        "text/html; charset=\"utf\\ 8\"",
        "text/html; charset=\"utf-8\r\nX: y\"", "text/html; charset=\"utf-8",
        "text/html; charset", "text/htmlx", "text/plain; charset=utf-8",
    ]
    for mediaType in rejected {
        for declared in [true, false] {
            #expect(throws: InboxError.invalidMedia) {
                try brief(html, declared: declared, mediaType: mediaType)
            }
        }
    }
}

@Test func embeddedBriefImages() throws {
    let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk"
        + "+A8AAQUBAScY42YAAAAASUVORK5CYII="
    let image = "data:image/png;base64," + png
    let markup = """
    <img src="\(image)"><img src='\(image)'>
    <img srcset="\(image) 1x, \(image) 2x">
    <picture><source srcset='\(image) 2x'><img></picture>
    <img srcset="\(image), \(image) 2x">
    <img srcset="data:image/png;base64,invalid 400w,\(image) 800w">
    <style>body { background: url( \(image) ) }</style>
    <div style="background-image: url('\(image)')"></div>
    <img src="  \(image)\t"><img src='\(image.dropLast())&#61;'>
    <div style="background-image: url(&quot;\(image)&quot;)"></div>
    """
    let blocked = """
    src="\(image)" url(\(image)) <!-- <img src='\(image)'> -->
    <script>let s = "<img src='\(image)'>";</script>
    <img data-src='\(image)' alt="src='\(image)'">
    <div srcset="\(image) 1x"></div><img srcset="data:image/svg+xml;base64,\(png) 2x">
    <img src='\(image)#bad'><img src='data:image/jpeg;base64,\(png)'>
    <img src='data:image/png;base64,not_base64'><img src='\(image.dropLast(8))'>
    <img src='data:image/gif;base64,\(png)'><img src='data:image/svg+xml;base64,\(png)'>
    <style>/* url(\(image)) */ a { content: "url(\(image))" }</style>
    <style>a { background: url(&quot;\(image)&quot;) }</style>
    """
    let prefix = Data([0x80, 0x93, 0x94]) + Data(repeating: 32, count: 450_000)
    let original = prefix + Data((markup + blocked).utf8)
    for declared in [true, false] {
        let policy = try brief(original, declared: declared,
                               mediaType: "TEXT/HTML;Charset=\"windows-1252\"")
        let csp = try #require(policy.headers["Content-Security-Policy"])
        #expect(!csp.contains("data:") && csp.contains("img-src meatbox-brief:"))
        #expect(csp.contains("script-src 'none'") == !declared)
        #expect((policy.validator != nil) == declared)
        #expect((policy.metadata != nil) == declared)
        let address = policy.url.appending(path: "images/0")
        #expect(!policy.allows(address))
        let resource = try #require(policy.resource(for: address))
        #expect(resource.headers["Content-Type"] == "image/png")
        #expect(resource.data == Data(base64Encoded: png))
        #expect(policy.resource(for: policy.url.appending(path: "images/1")) == nil)
        let rendered = markup
            .replacingOccurrences(of: image.dropLast() + "&#61;", with: address.absoluteString)
            .replacingOccurrences(of: image, with: address.absoluteString)
        #expect(policy.html == prefix + Data((rendered + blocked).utf8))
        #expect(policy.digest.stringValue == "sha256:" + SHA256.hash(data: original).hex)
    }
}

@Test func briefPixelBudgetAppliesPerImage() throws {
    let images = try [2047, 2048, 2049].map { try encoded("public.png", width: $0, height: 3072) }
    let oversized = try encoded("public.png", width: 4097, height: 4096)
    let blocked = "<img src='data:image/png;base64,\(oversized.base64EncodedString())'>"
    let markup = images.map { "<img src='data:image/png;base64,\($0.base64EncodedString())'>" }
    let policy = try brief(Data((markup.joined() + blocked).utf8))
    var rendered = ""
    for (index, bytes) in images.enumerated() {
        let address = policy.url.appending(path: "images/\(index)")
        rendered += "<img src='\(address)'>"
        #expect(policy.resource(for: address)?.data == bytes)
    }
    #expect(policy.resource(for: policy.url.appending(path: "images/3")) == nil)
    #expect(policy.html == Data((rendered + blocked).utf8))
}
