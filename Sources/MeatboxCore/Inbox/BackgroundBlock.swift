import Foundation

public enum BackgroundBlock: Equatable, Sendable {
    case heading(level: Int, runs: [BackgroundRun])
    case paragraph([BackgroundRun])
    case listItem(marker: String, depth: Int, runs: [BackgroundRun])

    public static func blocks(in source: String) throws -> [BackgroundBlock] {
        let inline = try NSRegularExpression(pattern: #"`([^`\n]+)`|"#
            + #"(?<![\w*/])\*\*(?=[^\s*/])([^\n]+?)(?<=[^\s*/])\*\*(?![\w*/])|"#
            + #"(?<![\w*/])\*(?=[^\s*/])([^*\n]+?)(?<=[^\s*/])\*(?![\w*/])"#)
        var blocks: [BackgroundBlock] = []
        var lines: [String] = []
        var marker: String?
        var depth = 0
        var widths: [Int] = []

        func finish() {
            guard !lines.isEmpty else { return }
            let runs = BackgroundRun.runs(in: lines.joined(separator: "\n"), matching: inline)
            if let marker {
                blocks.append(.listItem(marker: marker, depth: depth, runs: runs))
            } else {
                blocks.append(.paragraph(runs))
            }
            lines.removeAll()
            marker = nil
        }

        for raw in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                finish()
            } else if let (prefix, text) = markedLine(line) {
                finish()
                if prefix.first == "#" {
                    widths.removeAll()
                    let runs = BackgroundRun.runs(in: text, matching: inline)
                    blocks.append(.heading(level: prefix.count, runs: runs))
                } else {
                    let width = raw.prefix(while: \.isWhitespace).count
                    widths.removeAll { $0 >= width }
                    depth = widths.count
                    widths.append(width)
                    marker = prefix
                    lines.append(text)
                }
            } else {
                if marker == nil {
                    widths.removeAll()
                }
                lines.append(line)
            }
        }
        finish()
        return blocks
    }

    private static func markedLine(_ line: String) -> (String, String)? {
        guard let space = line.firstIndex(where: \.isWhitespace) else { return nil }
        let prefix = line[..<space]
        let text = line[space...].trimmingCharacters(in: .whitespacesAndNewlines)
        switch prefix {
        case "-", "*", "+", "•": return ("•", text)
        case "#", "##", "###", "####", "#####", "######": return (String(prefix), text)
        default:
            guard prefix.count > 1, prefix.last == "." || prefix.last == ")",
                  prefix.dropLast().allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return (String(prefix), text)
        }
    }
}

public enum BackgroundRun: Equatable, Sendable {
    case text(String)
    case code(String)
    case strong(String)
    case emphasis(String)

    fileprivate static func runs(
        in source: String, matching inline: NSRegularExpression
    ) -> [BackgroundRun] {
        let kinds = [code, strong, emphasis]
        let text = source as NSString
        var runs: [BackgroundRun] = []
        var cursor = 0
        for match in inline.matches(in: source, range: NSRange(0 ..< text.length)) {
            if cursor < match.range.location {
                runs.append(.text(text.substring(with: NSRange(cursor ..< match.range.location))))
            }
            for (group, kind) in zip(1..., kinds) where match.range(at: group).length > 0 {
                runs.append(kind(text.substring(with: match.range(at: group))))
            }
            cursor = NSMaxRange(match.range)
        }
        if cursor < text.length {
            runs.append(.text(text.substring(from: cursor)))
        }
        return runs
    }
}
