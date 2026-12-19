import Foundation

public extension Attachment {
    var isTextEvidence: Bool {
        !isHTML && BlindMetadataSanitizer.mimeType(mediaType).hasPrefix("text/")
    }

    var isMarkdown: Bool {
        let type = BlindMetadataSanitizer.mimeType(mediaType)
        if type == "text/markdown" || type == "text/x-markdown" {
            return true
        }
        return isTextEvidence && [label, accessibleDescription].compactMap(\.self)
            .contains { $0.lowercased().hasSuffix(".md") }
    }
}

public enum EvidenceText: Sendable {
    case plain(String)
    case markdown([Block])

    public enum Kind: Sendable {
        case heading, subheading, bullet, paragraph, table, codeBlock
    }

    public struct Block: Sendable {
        public let kind: Kind
        public let text: AttributedString
        public let headers: [AttributedString]
        public let rows: [[AttributedString]]

        fileprivate init(_ line: Substring) {
            let content: Substring
            if line.hasPrefix("# ") {
                kind = .heading
                content = line.dropFirst(2)
            } else if line.hasPrefix("## ") || line.hasPrefix("### ") {
                kind = .subheading
                content = line.drop(while: { $0 == "#" }).dropFirst()
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                kind = .bullet
                content = line.dropFirst(2)
            } else {
                kind = .paragraph
                content = line
            }
            text = Self.inline(content)
            headers = []
            rows = []
        }

        fileprivate init(code: [Substring]) {
            kind = .codeBlock
            text = AttributedString(code.joined(separator: "\n"))
            headers = []
            rows = []
        }

        fileprivate init(headers: [Substring], rows: [[Substring]]) {
            kind = .table
            text = AttributedString()
            self.headers = headers.map(Self.inline)
            self.rows = rows.map { $0.map(Self.inline) }
        }

        private static func inline(_ content: Substring) -> AttributedString {
            let options = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
            return (try? AttributedString(markdown: String(content), options: options))
                ?? AttributedString(String(content))
        }
    }

    public init(_ text: String, item: Attachment) {
        if item.isMarkdown {
            self = .markdown(Self.parseMarkdown(text))
        } else {
            self = .plain(text)
        }
    }

    private static func parseMarkdown(_ text: String) -> [Block] {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var blocks: [Block] = []
        var index = 0
        while index < lines.count {
            if let fence = fence(lines[index]) {
                index += 1
                var code: [Substring] = []
                while index < lines.count, !closes(lines[index], fence) {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(Block(code: code))
            } else if lines[index].allSatisfy(\.isWhitespace) {
                index += 1
            } else if let headers = tableHeader(lines, at: index) {
                index += 2
                var rows: [[Substring]] = []
                while index < lines.count, let cells = tableCells(lines[index]) {
                    rows.append(cells)
                    index += 1
                }
                blocks.append(Block(headers: headers, rows: rows))
            } else {
                blocks.append(Block(lines[index]))
                index += 1
            }
        }
        return blocks
    }

    private static func fence(_ line: Substring) -> Substring? {
        let indented = line.drop { $0 == " " }
        guard let mark = indented.first, mark == "`" || mark == "~" else { return nil }
        let marker = indented.prefix { $0 == mark }
        return marker.count >= 3 ? marker : nil
    }

    private static func closes(_ line: Substring, _ fence: Substring) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= fence.count && trimmed.allSatisfy { $0 == fence.first }
    }

    private static func tableHeader(_ lines: [Substring], at index: Int) -> [Substring]? {
        guard index + 1 < lines.count, let headers = tableCells(lines[index]) else { return nil }
        return isTableSeparator(lines[index + 1], count: headers.count) ? headers : nil
    }

    private static func tableCells(_ line: Substring) -> [Substring]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var body = Substring(trimmed)
        if body.hasPrefix("|") {
            body = body.dropFirst()
        }
        if body.hasSuffix("|"), !body.hasSuffix("\\|") {
            body = body.dropLast()
        }
        var cells: [Substring] = []
        var current = ""
        var escaped = false
        for character in body {
            if escaped {
                if character == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(Substring(current.trimmingCharacters(in: .whitespaces)))
                current = ""
            } else {
                current.append(character)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(Substring(current.trimmingCharacters(in: .whitespaces)))
        return cells.count >= 2 ? cells : nil
    }

    private static func isTableSeparator(_ line: Substring, count: Int) -> Bool {
        guard let cells = tableCells(line), cells.count == count else { return false }
        return cells.allSatisfy { cell in
            var inner = cell
            if inner.hasPrefix(":") {
                inner = inner.dropFirst()
            }
            if inner.hasSuffix(":") {
                inner = inner.dropLast()
            }
            return inner.count >= 3 && inner.allSatisfy { $0 == "-" }
        }
    }
}
