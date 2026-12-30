import CoreText
import CryptoKit
import Foundation
import NaturalLanguage

enum SummaryGrounding {
    struct ChoiceOption: Equatable, Sendable {
        let raw: String
        let words: [String]
    }

    struct ChoiceModel {
        let prompt: String
        let cacheKey: Data
        let options: [ChoiceOption]
        let allowedWords: Set<String>
    }

    struct WordToken: Equatable, Sendable {
        let word: String
        let lemma: String
    }

    static let summaryWidth: Double = 356
    static let summaryFontSize: CGFloat = 13.5
    static let maxSummaryLines = 3

    private static let metaPrefixes = [
        "summary:", "summary of ", "summarize:", "summarize ", "summarizing ",
        "here is ", "here's ", "here’s ", "you are asked", "the user is asked",
        "this request ", "the request ",
    ]

    private static let framingWords: Set<String> = [
        "a", "about", "among", "an", "and", "are", "as", "at", "be", "between", "by", "can",
        "choice", "choices", "choose", "could", "decide", "do", "does", "for", "from", "how",
        "if", "in", "is", "of", "on", "option", "options", "or", "pick", "regarding", "review",
        "select", "should", "that", "the", "these", "this", "those", "to", "versus", "vs", "was",
        "were", "what", "when", "where", "whether", "which", "who", "why", "will", "with", "would",
        "'s",
    ]

    private static let pronounWords: Set<String> = [
        "we", "us", "our", "ours", "they", "them", "their",
    ]

    static func permissionFallback(
        _ spec: PermissionSpec, blinded: Bool, action: String
    ) -> String {
        let task = clean(spec.action)
        let vendor = clean(spec.vendor)
        let parts = task.localizedCaseInsensitiveContains(vendor) ? [task] : [task, vendor]
        let line = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        return blinded || line.isEmpty ? action : line
    }

    static func choiceModel(
        row: PendingDecisionSummary, request: DecisionRequest, title: String, instructions: String
    ) -> ChoiceModel? {
        guard case let .choice(spec) = request.interaction else { return nil }
        let question = singleLine(request.presentation.question)
        let labels = spec.choices.map { singleLine($0.label) }.filter { !$0.isEmpty }
        guard !question.isEmpty, !labels.isEmpty else { return nil }
        let prompt = "Question: \(question)\nOptions: \(labels.joined(separator: "; "))"
        let cacheKey = digest([
            "v2", instructions, row.accountId.stringValue, row.id.stringValue,
            String(row.expectedRevision), title, prompt,
        ])
        let options = labels.map { ChoiceOption(raw: $0, words: tokens(in: $0).map(\.word)) }
        return ChoiceModel(
            prompt: prompt,
            cacheKey: cacheKey,
            options: options,
            allowedWords: sourceWords(from: [question] + labels)
        )
    }

    static func digest(_ parts: [String]) -> Data {
        var hasher = SHA256()
        for part in parts {
            let bytes = Data(part.utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }
        return Data(hasher.finalize())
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
        let font = CTFontCreateUIFontForLanguage(.system, summaryFontSize, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, summaryFontSize, nil)
        let attributes = [kCTFontAttributeName: font] as CFDictionary
        guard let attributed = CFAttributedStringCreate(nil, text as CFString, attributes) else {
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

    static func hasMetaPrefix(_ output: String) -> Bool {
        let lowered = output.lowercased()
        return lowered == "summary" || lowered == "summarize"
            || metaPrefixes.contains { lowered.hasPrefix($0) }
    }

    static func duplicates(_ candidate: String, _ title: String) -> Bool {
        if candidate.caseInsensitiveCompare(title) == .orderedSame {
            return true
        }
        if clean(candidate).caseInsensitiveCompare(clean(title)) == .orderedSame {
            return true
        }
        let candidateWords = tokens(in: candidate).map(\.word)
        let titleWords = tokens(in: title).map(\.word)
        return !candidateWords.isEmpty && candidateWords == titleWords
    }

    static func tokens(in text: String) -> [WordToken] {
        let normalized = text.replacingOccurrences(of: "\u{2019}", with: "'")
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = normalized
        var result: [WordToken] = []
        let range = normalized.startIndex ..< normalized.endIndex
        tagger.enumerateTags(
            in: range,
            unit: .word,
            scheme: .lemma,
            options: [.omitWhitespace, .omitPunctuation]
        ) { tag, tokenRange in
            let word = String(normalized[tokenRange]).lowercased()
            let lemma = tag?.rawValue.lowercased() ?? word
            result.append(WordToken(word: word, lemma: lemma))
            return true
        }
        return result
    }

    static func sourceWords(from texts: [String]) -> Set<String> {
        var words: Set<String> = []
        for text in texts {
            for token in tokens(in: text) {
                words.insert(token.word)
                if !pronounWords.contains(token.word) {
                    words.insert(token.lemma)
                }
            }
        }
        return words
    }

    static func isGrounded(_ outputTokens: [WordToken], allowedWords: Set<String>) -> Bool {
        outputTokens.allSatisfy { token in
            allowedWords.contains(token.word)
                || (!pronounWords.contains(token.word) && allowedWords.contains(token.lemma))
                || framingWords.contains(token.word)
        }
    }

    static func namesEveryOption(
        _ options: [ChoiceOption], in output: String, outputWords: [String]
    ) -> Bool {
        var used = Array(repeating: false, count: outputWords.count)
        let ordered = options.sorted { $0.words.count > $1.words.count }
        for option in ordered {
            if option.words.isEmpty {
                guard output.localizedCaseInsensitiveContains(option.raw) else { return false }
                continue
            }
            guard let start = findUnusedSubsequence(option.words, in: outputWords, used: used)
            else { return false }
            for index in start ..< (start + option.words.count) {
                used[index] = true
            }
        }
        return true
    }

    private static func findUnusedSubsequence(
        _ needle: [String], in haystack: [String], used: [Bool]
    ) -> Int? {
        guard !needle.isEmpty, needle.count <= haystack.count else { return nil }
        for start in 0 ... (haystack.count - needle.count) {
            var matched = true
            for offset in 0 ..< needle.count {
                if used[start + offset] || haystack[start + offset] != needle[offset] {
                    matched = false
                    break
                }
            }
            if matched {
                return start
            }
        }
        return nil
    }
}
