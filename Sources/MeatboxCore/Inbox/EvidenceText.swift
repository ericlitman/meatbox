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

    public enum Kind: Sendable, Equatable {
        case heading, subheading, paragraph, table, codeBlock
        case listItem(marker: String?, depth: Int)
    }

    public struct Block: Sendable {
        public let kind: Kind
        public private(set) var text = AttributedString()
        public private(set) var headers: [AttributedString] = []
        public private(set) var rows: [[AttributedString]] = []
        fileprivate let group: Int?
        private var part: Int?
        private var row: Int?

        fileprivate init(_ components: [PresentationIntent.IntentType], listed: inout Set<Int>) {
            let lists = components.filter(\.kind.isList)
            let container = components.first { $0.kind.isTable || $0.kind.isListItem }
                ?? components.first
            group = container?.identity
            switch container?.kind {
            case let .table(columns):
                kind = .table
                headers = Array(repeating: AttributedString(), count: columns.count)
            case let .listItem(ordinal):
                let marker = lists.first?.kind == .orderedList ? "\(ordinal)." : "•"
                let first = group.map { listed.insert($0).inserted } ?? false
                kind = .listItem(marker: first ? marker : nil, depth: lists.count)
            case let .header(level): kind = level == 1 ? .heading : .subheading
            case .codeBlock: kind = .codeBlock
            default: kind = .paragraph
            }
        }

        fileprivate mutating func append(
            _ run: AttributedString, _ components: [PresentationIntent.IntentType]
        ) {
            guard kind == .table else {
                let inner = components.first?.identity
                if part != nil, inner != part {
                    text.append(AttributedString("\n"))
                }
                text.append(run)
                part = inner
                return
            }
            guard case let .tableCell(column) = components.first?.kind,
                  headers.indices.contains(column),
                  let line = components.first(where: \.kind.isTableRow) else { return }
            if line.kind == .tableHeaderRow {
                headers[column].append(run)
                return
            }
            if line.identity != row {
                rows.append(Array(repeating: AttributedString(), count: headers.count))
                row = line.identity
            }
            rows[rows.count - 1][column].append(run)
        }
    }

    public init(_ text: String, item: Attachment) {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible
        )
        if item.isMarkdown, let parsed = try? AttributedString(markdown: text, options: options) {
            self = .markdown(Self.blocks(parsed))
        } else {
            self = .plain(text)
        }
    }

    private static func blocks(_ parsed: AttributedString) -> [Block] {
        var blocks: [Block] = []
        var listed = Set<Int>()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            var run = AttributedString(parsed[range])
            sanitizeLinks(&run)
            while run.characters.last == "\n" {
                run.characters.removeLast()
            }
            let components = intent?.components ?? []
            let block = Block(components, listed: &listed)
            if block.group == nil || blocks.last?.group != block.group {
                blocks.append(block)
            }
            blocks[blocks.count - 1].append(run, components)
        }
        return blocks
    }

    private static func sanitizeLinks(_ run: inout AttributedString) {
        for (link, range) in run.runs[\.link] {
            if let link, !BackgroundRun.validAbsoluteURL(link) {
                run[range].link = nil
            }
        }
    }
}

private extension PresentationIntent.Kind {
    var isTable: Bool {
        if case .table = self {
            true
        } else {
            false
        }
    }

    var isListItem: Bool {
        if case .listItem = self {
            true
        } else {
            false
        }
    }

    var isList: Bool {
        self == .orderedList || self == .unorderedList
    }

    var isTableRow: Bool {
        switch self {
        case .tableHeaderRow, .tableRow: true
        default: false
        }
    }
}
