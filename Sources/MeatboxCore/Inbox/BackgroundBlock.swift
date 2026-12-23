import Foundation

public enum BackgroundBlock: Equatable, Sendable {
    case heading(level: Int, runs: [BackgroundRun])
    case paragraph([BackgroundRun])
    case listItem(marker: String, depth: Int, runs: [BackgroundRun])

    public static func blocks(in source: String) -> [BackgroundBlock] {
        var blocks: [BackgroundBlock] = []
        var lines: [String] = []
        var marker: String?
        var depth = 0
        var widths: [Int] = []

        func finish() {
            guard !lines.isEmpty else { return }
            let runs = BackgroundRun.runs(in: lines.joined(separator: "\n"))
            if let marker {
                blocks.append(.listItem(marker: marker, depth: depth, runs: runs))
            } else {
                blocks.append(.paragraph(runs))
            }
            lines.removeAll(); marker = nil
        }
        for raw in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                finish()
            } else if let (prefix, text) = markedLine(line) {
                finish()
                if prefix.first == "#" {
                    widths.removeAll()
                    blocks.append(.heading(level: prefix.count, runs: BackgroundRun.runs(in: text)))
                } else {
                    let width = raw.prefix(while: \.isWhitespace).count
                    widths.removeAll { $0 >= width }; depth = widths.count; widths.append(width)
                    marker = prefix; lines.append(text)
                }
            } else {
                if marker == nil {
                    widths.removeAll()
                }
                lines.append(line)
            }
        }
        finish(); return blocks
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
    case strong([BackgroundRun])
    case emphasis([BackgroundRun])
    case link(label: String, destination: URL)

    public static func validAbsoluteURL(_ value: String) -> URL? {
        guard !value.isEmpty,
              !value.unicodeScalars
              .contains(where: { $0.properties.isWhitespace || $0.value < 32 || $0.value == 127 }),
              let colon = value.firstIndex(of: ":") else { return nil }
        let scheme = value[..<colon]
        guard let first = scheme.first, first.isASCII, first.isLetter,
              scheme.dropFirst()
              .allSatisfy({
                  $0
                      .isASCII &&
                      ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".") }),
              let url = URL(string: value), url.scheme != nil else { return nil }
        let target = value[value.index(after: colon)...]
        guard !target.allSatisfy({ $0 == "/" }) else { return nil }
        if scheme.lowercased() == "http" || scheme.lowercased() == "https" {
            guard let host = url.host, !host.isEmpty else { return nil }
        }
        return url
    }

    public static func validAbsoluteURL(_ url: URL) -> Bool {
        validAbsoluteURL(url.absoluteString) != nil
    }

    private static func bracketClose(at index: Int, characters: [Character]) -> Int? {
        guard characters[index] == "[" else { return nil }
        var close = index + 1
        while close < characters.count {
            if characters[close] == "[" || characters[close].isNewline {
                return nil
            }
            if characters[close] == "]" {
                return close
            }
            close += 1
        }
        return nil
    }

    private static func namedLink(
        at index: Int, characters: [Character]
    ) -> (BackgroundRun, Int)? {
        guard characters[index] == "[",
              let close = bracketClose(at: index, characters: characters), close > index,
              close + 1 < characters.count, characters[close + 1] == "(" else { return nil }
        let label = String(characters[(index + 1) ..< close])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty,
              !label.contains(where: { $0 == "[" || $0 == "]" || $0.isNewline }) else { return nil }
        var depth = 1
        var end = close + 2
        while end < characters.count, !characters[end].isNewline {
            if characters[end] == "(" {
                depth += 1
            }
            if characters[end] == ")" {
                depth -= 1; if depth == 0 {
                    break
                }
            }
            end += 1
        }
        guard end < characters.count, !characters[end].isNewline,
              let url = validAbsoluteURL(String(characters[(close + 2) ..< end])
                  .trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return (.link(label: label, destination: url), end + 1)
    }

    private static func schemeCharacter(_ character: Character) -> Bool {
        character
            .isLetter || character.isNumber || "+-.".contains(character)
    }

    private static func bareLinkEnd(from start: Int, characters: [Character]) -> Int {
        var end = start
        var depth = 0
        var brackets = 0
        while end < characters.count {
            let character = characters[end]
            let control = character.unicodeScalars.contains { $0.value < 32 }
            if character.isWhitespace || control {
                break
            }
            if character == "\"" || character == "'" || character == "<" || character == ">" {
                break
            }
            if character == "(" {
                depth += 1
            }
            if character == ")" {
                if depth == 0 {
                    break
                }; depth -= 1
            }
            if character == "[" {
                brackets += 1
            }
            if character == "]" {
                if brackets == 0 {
                    break
                }; brackets -= 1
            }
            end += 1
        }
        return end
    }

    private static func bareLink(at index: Int, characters: [Character]) -> (BackgroundRun, Int)? {
        guard index == 0 || !characters[index - 1].isLetter && !characters[index - 1]
            .isNumber && characters[index - 1] != "_",
            characters[index].isLetter else { return nil }
        var colon = index + 1
        while colon < characters.count && schemeCharacter(characters[colon]) {
            colon += 1
        }
        guard colon + 2 < characters.count, characters[colon] == ":", characters[colon + 1] == "/",
              characters[colon + 2] == "/" else { return nil }
        let end = bareLinkEnd(from: colon + 3, characters: characters)
        var destination = String(characters[index ..< end])
        while let last = destination.last, ".,!?;:…？！".contains(last) {
            destination.removeLast()
        }
        guard let url = validAbsoluteURL(destination) else { return nil }
        let scheme = url.scheme?.lowercased() ?? destination
        let label = (scheme == "http" || scheme == "https") ? (url.host ?? scheme).lowercased()
            .replacingOccurrences(
                of: "^www\\.",
                with: "",
                options: .regularExpression
            ) : scheme
        return (.link(label: label, destination: url), index + destination.count)
    }

    fileprivate static func runs(in source: String) -> [BackgroundRun] {
        let characters = Array(source)
        var runs: [BackgroundRun] = []
        var plain = ""
        func flush() {
            guard !plain.isEmpty else { return }
            if case let .text(previous)? = runs.last {
                runs[runs.count - 1] = .text(previous + plain)
            } else {
                runs.append(.text(plain))
            }
            plain = ""
        }
        var cursor = 0
        while cursor < characters.count {
            if let end = codeEnd(at: cursor, characters: characters) {
                flush(); runs
                    .append(.code(String(characters[(cursor + 1) ..< end]))); cursor = end +
                    1; continue
            }
            if let (run, end) = namedLink(
                at: cursor,
                characters: characters
            ) {
                flush(); runs.append(run); cursor = end; continue
            }
            if let end = invalidLinkEnd(
                at: cursor,
                characters: characters
            ) {
                plain += String(characters[cursor ..< end]); cursor = end; continue
            }
            if let (run, end) = bareLink(at: cursor, characters: characters) {
                flush(); runs.append(run); cursor = end; continue
            }
            if let (run, end) = strongRun(at: cursor, characters: characters) {
                flush(); runs.append(run); cursor = end; continue
            }
            if let (run, end) = emphasisRun(at: cursor, characters: characters) {
                flush(); runs.append(run); cursor = end; continue
            }
            plain.append(characters[cursor]); cursor += 1
        }
        flush(); return runs
    }
}

private extension BackgroundRun {
    private static func formattingSkipEnd(
        at index: Int, characters: [Character]
    ) -> Int? {
        if let end = codeEnd(at: index, characters: characters) {
            return end + 1
        }
        if let (run, end) = namedLink(at: index, characters: characters), case .link = run {
            return end
        }
        return nil
    }

    private static func strongRun(
        at cursor: Int, characters: [Character]
    ) -> (BackgroundRun, Int)? {
        let boundary = cursor == 0 || !characters[cursor - 1].isLetter && !characters[cursor - 1]
            .isNumber && !"_/*".contains(characters[cursor - 1])
        guard characters[cursor] == "*", cursor + 2 < characters.count,
              characters[cursor + 1] == "*",
              boundary, !characters[cursor + 2].isWhitespace,
              !"*/".contains(characters[cursor + 2]), !characters[cursor + 2].isNewline
        else {
            return nil
        }
        var end = cursor + 2
        while end + 1 < characters.count {
            if characters[end].isNewline {
                break
            }
            if let skip = formattingSkipEnd(at: end, characters: characters) {
                end = skip
                continue
            }
            guard characters[end] == "*", characters[end + 1] == "*" else {
                end += 1
                continue
            }
            guard !characters[end - 1].isWhitespace, !"*/".contains(characters[end - 1]),
                  !characters[(cursor + 2) ..< end].contains(where: \.isNewline),
                  end + 2 == characters.count || !"_/*".contains(characters[end + 2]) &&
                  !characters[end + 2].isLetter && !characters[end + 2].isNumber
            else {
                end += 1; continue
            }
            let inner = runs(in: String(characters[(cursor + 2) ..< end]))
            if inner.count == 1, case let .text(text) = inner[0] {
                return (.strong([.text(text)]), end + 2)
            }
            return (.strong(inner), end + 2)
        }
        return nil
    }

    private static func emphasisRun(
        at cursor: Int, characters: [Character]
    ) -> (BackgroundRun, Int)? {
        let boundary = cursor == 0 || !characters[cursor - 1].isLetter && !characters[cursor - 1]
            .isNumber && !"_/*".contains(characters[cursor - 1])
        guard characters[cursor] == "*", cursor + 1 < characters.count,
              characters[cursor + 1] != "*",
              boundary, !characters[cursor + 1].isWhitespace,
              !"*/".contains(characters[cursor + 1]), !characters[cursor + 1].isNewline
        else {
            return nil
        }
        var end = cursor + 1
        while end < characters.count {
            if characters[end].isNewline {
                return nil
            }
            if let skip = formattingSkipEnd(at: end, characters: characters) {
                end = skip
                continue
            }
            guard characters[end] == "*" else {
                end += 1
                continue
            }
            guard end > cursor + 1, !characters[end - 1].isWhitespace,
                  !"*/".contains(characters[end - 1]),
                  end + 1 == characters.count || !"_/*".contains(characters[end + 1]) &&
                  !characters[end + 1].isLetter && !characters[end + 1].isNumber
            else {
                return nil
            }
            let inner = runs(in: String(characters[(cursor + 1) ..< end]))
            if inner.count == 1, case let .text(text) = inner[0] {
                return (.emphasis([.text(text)]), end + 1)
            }
            return (.emphasis(inner), end + 1)
        }
        return nil
    }

    private static func codeEnd(at cursor: Int, characters: [Character]) -> Int? {
        guard characters[cursor] == "`",
              let end = (cursor + 1 ..< characters.count).first(where: { characters[$0] == "`" }),
              end > cursor + 1,
              !characters[(cursor + 1) ..< end].contains(where: \.isNewline) else { return nil }
        return end
    }

    private static func invalidLinkEnd(at cursor: Int, characters: [Character]) -> Int? {
        guard characters[cursor] == "[",
              let close = bracketClose(at: cursor, characters: characters), close > cursor,
              close + 1 < characters.count,
              characters[close + 1] == "(" else { return nil }
        var depth = 1
        var end = close + 2
        while end < characters.count, !characters[end].isNewline {
            if characters[end] == "(" {
                depth += 1
            }
            if characters[end] == ")" {
                depth -= 1
                if depth == 0 {
                    return end + 1
                }
            }
            end += 1
        }
        end = close + 2
        while end < characters.count, !characters[end].isWhitespace, !characters[end].isNewline {
            end += 1
        }
        return end
    }
}

public extension BackgroundRun {
    var visibleText: String {
        switch self {
        case let .text(text), let .code(text): text
        case let .strong(runs), let .emphasis(runs): runs.visibleText
        case let .link(label, _): label
        }
    }

    static func visibleText(_ runs: [BackgroundRun]) -> String {
        runs.visibleText
    }
}

public extension [BackgroundRun] {
    var visibleText: String {
        map(\.visibleText).joined()
    }
}
