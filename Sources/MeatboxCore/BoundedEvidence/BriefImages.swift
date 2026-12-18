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
        let scan = try NSRegularExpression(
            pattern: "(?i)data:image/(png|jpeg|webp);base64,[A-Za-z0-9+/]+={0,2}"
        )
        let text = source as NSString
        var known: [String: URL] = [:]
        var offset = html.startIndex
        for match in scan.matches(in: source, range: NSRange(0 ..< text.length)) {
            let value = text.substring(with: match.range)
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
            self.html.append(html[offset ..< html.startIndex + match.range.location])
            self.html.append(contentsOf: address.absoluteString.utf8)
            offset = html.startIndex + NSMaxRange(match.range)
        }
        self.html.append(html[offset...])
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
