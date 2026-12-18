import Foundation
import ImageIO

struct BriefImages {
    private(set) var html = Data()
    private(set) var images: [URL: WebBriefPolicy.Resource] = [:]

    init(html: Data, url: URL) throws {
        guard let source = String(data: html, encoding: .isoLatin1),
              source.range(of: "data:image/", options: .caseInsensitive) != nil
        else {
            self.html = html
            return
        }
        var known: [String: URL] = [:]
        var offset = html.startIndex
        for (range, value) in try Self.imageURLs(in: source) {
            guard let comma = value.firstIndex(of: ",") else { continue }
            let key = value[..<comma].lowercased() + value[comma...]
            let address: URL
            if let existing = known[key] {
                address = existing
            } else {
                guard let image = raster(key) else { continue }
                address = url.appending(path: "images/\(images.count)")
                images[address] = image
                known[key] = address
            }
            self.html.append(html[offset ..< html.startIndex + range.location])
            self.html.append(contentsOf: address.absoluteString.utf8)
            offset = html.startIndex + NSMaxRange(range)
        }
        self.html.append(html[offset...])
    }

    private static func imageURLs(in source: String) throws -> [(NSRange, String)] {
        let tag = try NSRegularExpression(
            pattern: #"(?is)<!--.*?(?:-->|\z)|<([a-z][^\s/>]*)(?:[^"'>]++|"[^"]*"|'[^']*')*>"#
        )
        let attribute = try NSRegularExpression(
            pattern: #"(?i)\s+([^\s=/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|[^\s>]+)"#
        )
        let trimmed = try NSRegularExpression(
            pattern: #"(?s)[^\t\n\f\r ](?:.*[^\t\n\f\r ])?"#
        )
        let candidate = try NSRegularExpression(
            pattern: #"([^,\s](?:\S*[^,\s])?)(?:,+|\s[^,]*)?"#
        )
        let css = try NSRegularExpression(
            pattern: #"(?is)/\*.*?(?:\*/|\z)|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|"#
                + #"(?<![\w-])url\(\s*(["']?)(data:image/[^'"\s)]++)\1\s*\)"#
        )
        let patterns = ["img src": (trimmed, 0), "img srcset": (candidate, 1),
                        "source srcset": (candidate, 1)]
        let text = source as NSString
        let rawText = ["script", "style", "title", "textarea", "xmp", "iframe", "noembed",
                       "noframes"]
        var urls: [(NSRange, String)] = []
        var offset = 0
        while let match = tag.firstMatch(in: source, range: NSRange(offset ..< text.length)) {
            offset = NSMaxRange(match.range)
            guard match.range(at: 1).location != NSNotFound else { continue }
            let name = text.substring(with: match.range(at: 1)).lowercased()
            for field in attribute.matches(in: source, range: match.range) {
                let key = text.substring(with: field.range(at: 1)).lowercased()
                let value = field.range(at: field.range(at: 2).location == NSNotFound ? 3 : 2)
                let selected = key == "style" ? (css, 2) : patterns["\(name) \(key)"]
                guard value.location != NSNotFound, case let (pattern, group)? = selected
                else { continue }
                urls += try matches(pattern, group: group, in: decoded(text, value))
            }
            if rawText.contains(name) {
                let close = try NSRegularExpression(pattern: #"(?i)</\#(name)\s*>"#)
                guard let end = close.firstMatch(in: source, range: NSRange(offset ..< text.length))
                else { break }
                if name == "style" {
                    let raw = NSRange(offset ..< end.range.location)
                    urls += matches(css, group: 2, in: (text.substring(with: raw),
                                                        Array(offset ... end.range.location)))
                }
                offset = NSMaxRange(end.range)
            }
        }
        return urls
    }

    private static func matches(
        _ pattern: NSRegularExpression, group: Int, in value: (String, [Int])
    ) -> [(NSRange, String)] {
        let (text, offsets) = value
        return pattern.matches(in: text, range: NSRange(0 ..< offsets.count - 1)).compactMap {
            let range = $0.range(at: group)
            guard range.location != NSNotFound else { return nil }
            let original = NSRange(offsets[range.location] ..< offsets[NSMaxRange(range)])
            return (original, (text as NSString).substring(with: range))
        }
    }

    private static func decoded(_ text: NSString, _ range: NSRange) throws -> (String, [Int]) {
        let reference = try NSRegularExpression(
            pattern: "&(?:#[0-9]+|#[xX][0-9a-fA-F]+|quot|apos|amp|lt|gt);"
        )
        let named: [String: Unicode.Scalar] = [
            "quot": "\"", "apos": "'", "amp": "&", "lt": "<", "gt": ">",
        ]
        var units: [UInt16] = []
        var offsets: [Int] = []
        var cursor = range.location
        func copy(to end: Int) {
            for index in cursor ..< end {
                units.append(text.character(at: index))
                offsets.append(index)
            }
        }
        for match in reference.matches(in: text as String, range: range) {
            copy(to: match.range.location)
            let body = text.substring(with: NSRange(location: match.range.location + 1,
                                                    length: match.range.length - 2))
            let code = body.hasPrefix("#x") || body.hasPrefix("#X") ?
                UInt32(body.dropFirst(2), radix: 16) : UInt32(body.dropFirst(), radix: 10)
            let scalar = named[body] ?? code.flatMap(Unicode.Scalar.init) ?? "\u{FFFD}"
            let encoded = Array(String(scalar).utf16)
            units += encoded
            offsets += Array(repeating: match.range.location, count: encoded.count)
            cursor = NSMaxRange(match.range)
        }
        copy(to: NSMaxRange(range))
        offsets.append(NSMaxRange(range))
        return (String(decoding: units, as: UTF16.self), offsets)
    }

    private func raster(_ value: String) -> WebBriefPolicy.Resource? {
        guard let comma = value.firstIndex(of: ",") else { return nil }
        let mime: String
        let type: String
        switch value[..<comma] {
        case "data:image/png;base64": (mime, type) = ("image/png", "public.png")
        case "data:image/jpeg;base64": (mime, type) = ("image/jpeg", "public.jpeg")
        case "data:image/webp;base64": (mime, type) = ("image/webp", "org.webmproject.webp")
        default: return nil
        }
        let payload = String(value[value.index(after: comma)...])
        guard let data = Data(base64Encoded: payload), data.base64EncodedString() == payload,
              complete(data, mime: mime),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == type,
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
              as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= rasterPixelBudget / height,
              let image = CGImageSourceCreateImageAtIndex(
                  source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ), image.width == width, image.height == height,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return nil }
        return .init(data: data, headers: [
            "Content-Type": mime, "X-Content-Type-Options": "nosniff",
        ])
    }

    private func complete(_ data: Data, mime: String) -> Bool {
        switch mime {
        case "image/png":
            return data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
        case "image/jpeg":
            return data.suffix(2).elementsEqual([0xFF, 0xD9])
        default:
            guard data.count >= 12 else { return false }
            let size = data[4 ..< 8].reversed().reduce(0) { $0 * 256 + Int($1) }
            return size == data.count - 8
        }
    }
}
