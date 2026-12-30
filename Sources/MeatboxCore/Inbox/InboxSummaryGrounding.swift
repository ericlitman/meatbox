import CoreText
import Foundation

enum SummaryGrounding {
    static let summaryWidth: Double = 356
    static let summaryFontSize: CGFloat = 13.5
    static let maxSummaryLines = 3

    static func permissionFallback(
        _ spec: PermissionSpec, blinded: Bool, action: String
    ) -> String {
        let task = clean(spec.action)
        let vendor = clean(spec.vendor)
        let parts = task.localizedCaseInsensitiveContains(vendor) ? [task] : [task, vendor]
        let line = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        return blinded || line.isEmpty ? action : line
    }

    static func groundedFallback(
        title: String, candidates: [String?], action: String
    ) -> String {
        let normalizedTitle = singleLine(title)
        for candidate in candidates {
            let line = singleLine(candidate)
            guard !line.isEmpty, !duplicates(line, normalizedTitle),
                  fitsThreeLines(line) else { continue }
            return line
        }
        return action
    }

    static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        guard let font = CTFontCreateUIFontForLanguage(.system, summaryFontSize, nil),
              let attributed = CFAttributedStringCreate(
                  nil, text as CFString, [kCTFontAttributeName: font] as CFDictionary
              )
        else {
            return Int.max
        }
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let length = CFAttributedStringGetLength(attributed)
        var offset = 0
        var lines = 0
        while offset < length {
            let count = CTTypesetterSuggestLineBreak(typesetter, offset, summaryWidth)
            guard count > 0 else { return Int.max }
            offset += count
            lines += 1
        }
        return lines
    }

    static func fitsThreeLines(_ text: String) -> Bool {
        let count = lineCount(text)
        return count > 0 && count <= maxSummaryLines
    }

    static func singleLine(_ text: String?) -> String {
        (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func clean(_ text: String) -> String {
        let line = singleLine(text)
            .replacing(/^(?:[-•*]\s+)+/, with: "").replacing(/\.+$/, with: "")
        let pairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("'", "'"), ("‘", "’")]
        guard line.count > 1, pairs.contains(where: { line.first == $0.0 && line.last == $0.1 })
        else { return line }
        return String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            .replacing(/\.+$/, with: "")
    }

    static func duplicates(_ candidate: String, _ title: String) -> Bool {
        clean(candidate).caseInsensitiveCompare(clean(title)) == .orderedSame
    }
}
