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
        case heading, subheading, bullet, paragraph
    }

    public struct Block: Sendable {
        public let kind: Kind
        public let text: AttributedString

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
            let options = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
            text = (try? AttributedString(markdown: String(content), options: options))
                ?? AttributedString(String(content))
        }
    }

    public init(_ text: String, item: Attachment) {
        if item.isMarkdown {
            self = .markdown(text.split(whereSeparator: \.isNewline).map(Block.init))
        } else {
            self = .plain(text)
        }
    }
}
