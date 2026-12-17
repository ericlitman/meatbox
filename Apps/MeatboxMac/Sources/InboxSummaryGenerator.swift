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
    let cap: DecimalAmount?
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
            spec.totalCap.amount
        } else {
            nil
        }
        let action = Self.action(request)
        title = Self.clean(row.title)
        let question = Self.detail(request.presentation.question, excluding: [title])
        let summary = request.blinded ? nil :
            Self.detail(row.summary, cap: cap, excluding: [title, question])
        fallback = summary ?? (request.blinded || cap != nil ? action : question ?? action)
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
                append("Task", [spec.action])
                append("Vendor", [spec.vendor])
            case let .buildCheck(spec): append("Checks", spec.checks.map(\.label))
            case let .response(spec):
                append("Hint", [spec.promptHint], excluding: [title, question])
            case let .artifact(spec):
                append("Changes", [spec.whatChanged], excluding: [title])
            case let .subset(spec): append("Note", [spec.sharedBlocksNote])
            case .rank, .rate, .unknown: break
            }
            let replies = request.clarifications.compactMap { $0.reply?.text }.map(Self.clean)
            extraLines += replies.filter { !$0.isEmpty }
        }
        prompt = extraLines.isEmpty ? nil : (["Action: \(action)"] + extraLines)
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
            let task = /^(?:check|verify|test|review|confirm)\b|\bwhether\b|\?$/.ignoresCase()
            guard output.contains(task) else { return fallback }
        }
        if let cap, Self.repeatsCap(output, cap: cap) {
            return fallback
        }
        return output
    }

    private static func repeatsCap(_ text: String, cap: DecimalAmount) -> Bool {
        text.matches(of: /\d+(?:\.\d+)?/).contains { match in
            (try? DecimalAmount(String(match.output))) == cap
        }
    }

    private static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \"“”‘’'•-*."))
    }

    private static func detail(
        _ text: String?, cap: DecimalAmount? = nil, excluding duplicates: [String?]
    ) -> String? {
        let line = clean(text ?? "")
        guard !line.isEmpty else { return nil }
        if let cap, repeatsCap(line, cap: cap) {
            return nil
        }
        if duplicates.contains(where: { $0?.caseInsensitiveCompare(line) == .orderedSame }) {
            return nil
        }
        return line
    }

    static func studyCountText(_ count: Int, rank: Bool, blind: Bool = false) -> String {
        let noun = rank ? (blind ? "blind set" : "set") : "item"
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
            return "Rank \(studyCountText(spec.sets.count, rank: true, blind: spec.blind))"
        case let .rate(spec): return "Rate \(studyCountText(spec.items.count, rank: false))"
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

    func clear() {
        worker?.cancel()
        results.removeAll()
    }

    func inputs(in store: InboxStore) -> [InboxSummaryInput] {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, iOS 26.0, *), SystemLanguageModel.default.isAvailable {
                return store.projection[.toAnswer].compactMap { row in
                    guard let request = try? store.request(for: row) else { return nil }
                    let input = InboxSummaryInput(row, request: request)
                    return input.prompt == nil ? nil : input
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
                for input in inputs where results[input] == nil {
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
                    results[input] = output
                }
            }
        #endif
    }
}
