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
        let text = source as NSString
        var known: [String: URL] = [:]
        var offset = html.startIndex
        for range in try Self.imageURLs(in: source) {
            let value = text.substring(with: range)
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

    private static func imageURLs(in source: String) throws -> [NSRange] {
        let tag = try NSRegularExpression(
            pattern: #"(?is)<!--.*?(?:-->|\z)|<([a-z][^\s/>]*)(?:[^"'>]++|"[^"]*"|'[^']*')*>"#
        )
        let attribute = try NSRegularExpression(
            pattern: #"(?i)\s+([^\s=/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|[^\s>]+)"#
        )
        let candidate = try NSRegularExpression(
            pattern: #"([^,\s](?:\S*[^,\s])?)(?:,+|\s[^,]*)?"#
        )
        let text = source as NSString
        let rawText = ["script", "style", "title", "textarea", "xmp", "iframe", "noembed",
                       "noframes"]
        var ranges: [NSRange] = []
        var offset = 0
        while let match = tag.firstMatch(in: source, range: NSRange(offset ..< text.length)) {
            offset = NSMaxRange(match.range)
            guard match.range(at: 1).location != NSNotFound else { continue }
            let name = text.substring(with: match.range(at: 1)).lowercased()
            for field in attribute.matches(in: source, range: match.range) {
                let key = text.substring(with: field.range(at: 1)).lowercased()
                let value = field.range(at: field.range(at: 2).location == NSNotFound ? 3 : 2)
                guard value.location != NSNotFound else { continue }
                if key == "src", name == "img" {
                    ranges.append(value)
                } else if key == "srcset", name == "img" || name == "source" {
                    ranges += candidate.matches(in: source, range: value).map { $0.range(at: 1) }
                } else if key == "style" {
                    ranges += try cssURLs(in: source, range: value)
                }
            }
            if rawText.contains(name) {
                let close = try NSRegularExpression(pattern: #"(?i)</\#(name)\s*>"#)
                guard let end = close.firstMatch(in: source, range: NSRange(offset ..< text.length))
                else { break }
                if name == "style" {
                    ranges += try cssURLs(in: source, range: NSRange(offset ..< end.range.location))
                }
                offset = NSMaxRange(end.range)
            }
        }
        return ranges
    }

    private static func cssURLs(in source: String, range: NSRange) throws -> [NSRange] {
        let token = try NSRegularExpression(
            pattern: #"(?is)/\*.*?(?:\*/|\z)|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|"#
                + #"(?<![\w-])url\(\s*(["']?)(data:image/[^'"\s)]++)\1\s*\)"#
        )
        return token.matches(in: source, range: range).map { $0.range(at: 2) }
            .filter { $0.location != NSNotFound }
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
