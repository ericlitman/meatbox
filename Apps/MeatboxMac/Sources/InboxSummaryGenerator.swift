import Foundation
import MeatboxCore
import Observation
#if canImport(FoundationModels)
    import FoundationModels
#endif

struct InboxSummaryInput: Hashable {
    static let spendingAction = "Review the spending request"
    static let genericAction = "Review the request"

    let account: AccountId
    let id: RequestId
    let revision: UInt32
    let cap: MoneyAmount?
    let title: String
    let prompt: String?
    let fallback: String
    private let isBuildCheck: Bool

    init(_ row: PendingDecisionSummary, request: DecisionRequest) {
        account = row.accountId
        id = row.id
        revision = row.expectedRevision
        isBuildCheck = row.kind == .buildCheck
        cap = if case let .permission(spec) = request.interaction {
            spec.totalCap
        } else {
            nil
        }
        let action = Self.action(request)
        title = Self.clean(row.title)
        let question = Self.detail(request.presentation.question, excluding: [title])
        let summary = request.blinded ? nil :
            Self.detail(row.summary, cap: cap, excluding: [title, question])
        fallback = summary ?? (request.blinded || cap != nil ? action : question ?? action)
        var promptAction = action
        var extraLines = [question.map { "Question: \($0)" }, summary].compactMap(\.self)
        if !request.blinded {
            func append(_ label: String, _ values: [String?], excluding: [String?] = []) {
                let cleaned = values.compactMap { Self.detail($0, excluding: excluding) }
                if !cleaned.isEmpty {
                    extraLines.append("\(label): " + cleaned.joined(separator: ", "))
                }
            }
            switch request.interaction {
            case let .choice(spec): append("Options", spec.choices.map(\.label))
            case let .permission(spec):
                promptAction = "Approve spending"
                append("Task", [spec.action])
                append("Vendor", [spec.vendor])
            case let .buildCheck(spec): append("Checks", spec.checks.map(\.label))
            case let .response(spec):
                append("Hint", [spec.promptHint], excluding: [title, question])
            case let .artifact(spec):
                append("Changes", [spec.whatChanged], excluding: [title])
            case .subset, .rank, .rate, .unknown: break
            }
            let replies = request.clarifications.compactMap { $0.reply?.text }.map(Self.clean)
            extraLines += replies.filter { !$0.isEmpty }
        }
        prompt = extraLines.isEmpty ? nil : (["Action: \(promptAction)"] + extraLines)
            .joined(separator: "\n")
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(account)
        hasher.combine(id)
        hasher.combine(revision)
        hasher.combine(prompt)
        hasher.combine(title)
    }

    func summary(from response: String) -> String {
        var output = Self.clean(response.filter { !"\"“”".contains($0) })
        let prefixes = ["summarize the request:", "summarize:", "summary:"]
        if let prefix = prefixes.first(where: { output.lowercased().hasPrefix($0) }) {
            output = Self.clean(String(output.dropFirst(prefix.count)))
        }
        guard !output.isEmpty, !output.lowercased().hasPrefix("summarize "),
              output.caseInsensitiveCompare(title) != .orderedSame else { return fallback }
        if isBuildCheck {
            let phrasedAsCheck = /^(?:check|verify|test|review|confirm)\b|\bwhether\b|\?$/
                .ignoresCase()
            guard output.contains(phrasedAsCheck) else { return fallback }
        }
        if let cap, Self.mentionsCap(output, cap: cap) {
            return fallback
        }
        return output
    }

    private static let currencyCodes = Set(Locale.Currency.isoCurrencies.map(\.identifier))
    private static let currencyWords: Set<String> = {
        let english = Locale(identifier: "en_US")
        var names: Set = ["cent", "cents"]
        for code in currencyCodes {
            guard let name = english.localizedString(forCurrencyCode: code) else { continue }
            if let word = name.lowercased().split(whereSeparator: { !$0.isLetter }).last {
                names.insert(String(word))
                names.insert("\(word)s")
            }
        }
        return names
    }()

    private static func mentionsCap(_ text: String, cap: MoneyAmount) -> Bool {
        mentionsMoney(text, currency: cap.currency.stringValue) ||
            repeatsCap(text, cap: cap.amount)
    }

    private static func mentionsMoney(_ text: String, currency: String) -> Bool {
        if text.contains(/\p{Sc}/) || text.contains(/\b\d[\d,]*\.\d{2}\b/) {
            return true
        }
        let words = text.split { !$0.isLetter }
        let commonUnits = /dollars?|cents?|euros?|pounds?|pesos?|yen|rupees?|francs?/.ignoresCase()
        if words.contains(where: {
            $0.caseInsensitiveCompare(currency) == .orderedSame ||
                currencyCodes.contains(String($0)) ||
                $0.wholeMatch(of: commonUnits) != nil
        }) {
            return true
        }
        let cappedAmount =
            /\b(?:up to|cap(?:ped)? at|limit(?:ed)? to|max(?:imum)?(?: of)?|budget(?: of)?)\s+\S*\d/
                .ignoresCase()
        if text.contains(cappedAmount) {
            return true
        }
        let numberThenCode = /\b\d[\d,]*(?:\.\d+)?\s*([A-Za-z]{3})\b/
        if text.matches(of: numberThenCode).contains(where: {
            currencyCodes.contains($0.output.1.uppercased())
        }) {
            return true
        }
        return text.contains(where: \.isNumber) && words.contains {
            currencyWords.contains($0.lowercased())
        }
    }

    private static func repeatsCap(_ text: String, cap: DecimalAmount) -> Bool {
        text.matches(of: /\d+(?:,\d+)*(?:\.\d+)?/).contains { match in
            (try? DecimalAmount(match.output.filter { $0 != "," })) == cap
        }
    }

    private static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \"“”‘’'•-*."))
    }

    private static func detail(
        _ text: String?, cap: MoneyAmount? = nil, excluding duplicates: [String?]
    ) -> String? {
        let line = clean(text ?? "")
        guard !line.isEmpty else { return nil }
        if let cap, mentionsCap(line, cap: cap) {
            return nil
        }
        if duplicates.contains(where: { $0?.caseInsensitiveCompare(line) == .orderedSame }) {
            return nil
        }
        return line
    }

    enum StudyUnit {
        case items
        case sets(blind: Bool)
    }

    static func studyCountText(_ count: Int, unit: StudyUnit) -> String {
        let noun = switch unit {
        case .items: "item"
        case let .sets(blind): blind ? "blind set" : "set"
        }
        return "\(count) \(count == 1 ? noun : "\(noun)s")"
    }

    private static func action(_ request: DecisionRequest) -> String {
        switch request.interaction {
        case let .choice(spec):
            let count = spec.choices.count
            let options = count == 1 ? "option" : "options"
            return request.reviewsVisually ? "Compare \(count) visual \(options)" :
                "Choose from \(count) \(options)"
        case let .rank(spec):
            return "Rank \(studyCountText(spec.sets.count, unit: .sets(blind: spec.blind)))"
        case let .rate(spec): return "Rate \(studyCountText(spec.items.count, unit: .items))"
        case let .buildCheck(spec):
            let count = spec.checks.count
            return "Review \(count) \(count == 1 ? "build check" : "build checks")"
        case .response: return "Write a short reply"
        case .permission: return spendingAction
        case .subset: return "Select items to include"
        case .artifact: return "Review the attachment"
        case .unknown: return genericAction
        }
    }
}

@MainActor @Observable
final class InboxRowSummaries {
    private var results: [InboxSummaryInput: String] = [:]
    @ObservationIgnored private var holding = false
    @ObservationIgnored private var pending: [InboxSummaryInput: String] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?

    func text(for row: PendingDecisionSummary, request: DecisionRequest?) -> String {
        guard let request, request.identity == row.identity,
              request.authority.recipientId == row.accountId,
              request.revision.revision == row.expectedRevision
        else {
            return row.kind == .permission ? InboxSummaryInput.spendingAction :
                row.summary ?? InboxSummaryInput.genericAction
        }
        let input = InboxSummaryInput(row, request: request)
        return results[input] ?? input.fallback
    }

    func setHolding(_ held: Bool) {
        holding = held
        if !held, !pending.isEmpty {
            results.merge(pending) { _, new in new }
            pending.removeAll()
        }
    }

    func clear() {
        worker?.cancel()
        pending.removeAll()
        results.removeAll()
    }

    func inputs(in store: InboxStore) -> [InboxSummaryInput] {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, iOS 26.0, *), SystemLanguageModel.default.isAvailable {
                return store.projection[.toAnswer].compactMap { row in
                    guard let request = try? store.request(for: row) else { return nil }
                    return InboxSummaryInput(row, request: request)
                }
            }
        #endif
        return []
    }

    func update(_ inputs: [InboxSummaryInput], in store: InboxStore) {
        #if canImport(FoundationModels)
            guard #available(macOS 26.0, iOS 26.0, *) else { return }
            let previous = worker
            previous?.cancel()
            worker = Task(priority: .utility) {
                await previous?.value
                for input in inputs where results[input] == nil && pending[input] == nil {
                    guard let prompt = input.prompt else { continue }
                    guard !Task.isCancelled, SystemLanguageModel.default.isAvailable else { return }
                    let session = LanguageModelSession(model: .default, instructions: """
                    Rewrite the supplied request as one concise plain-English phrase stating what \
                    to decide or review. Start directly with the action, never with "You are asked \
                    to", "Summary", or "Summarize". Use only facts from the context, do not answer \
                    the question, and do not include prices. Return only the phrase.
                    """)
                    let output: String
                    do {
                        let response = try await session.respond(to: prompt)
                        output = input.summary(from: response.content)
                    } catch is CancellationError {
                        return
                    } catch {
                        output = input.fallback
                    }
                    guard !Task.isCancelled, SystemLanguageModel.default.isAvailable else { return }
                    guard let row = store.projection[.toAnswer].first(where: { $0.id == input.id }),
                          let request = try? store.request(for: row),
                          InboxSummaryInput(row, request: request) == input else { continue }
                    if holding {
                        pending[input] = output
                    } else {
                        results[input] = output
                    }
                }
            }
        #endif
    }
}
