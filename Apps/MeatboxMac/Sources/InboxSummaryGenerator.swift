import CryptoKit
import Foundation
import MeatboxCore
import Observation
#if canImport(FoundationModels)
    import FoundationModels
#endif

struct InboxSummaryInput: Equatable {
    static let spendingAction = "Review the spending request"
    static let genericAction = "Review the request"
    static let instructions = """
    Rewrite the supplied request as one concise plain-English phrase stating what \
    to decide or review. Start directly with the action, never with "You are asked \
    to", "Summary", or "Summarize". Use only facts from the context, do not answer \
    the question, and do not include prices. Return only the phrase.
    """

    let account: AccountId
    let id: RequestId
    let revision: UInt32
    let title: String
    let prompt: String?
    let fallback: String
    let cacheKey: Data?
    private let isBuildCheck: Bool

    init(_ row: PendingDecisionSummary, request: DecisionRequest) {
        account = row.accountId
        id = row.id
        revision = row.expectedRevision
        isBuildCheck = row.kind == .buildCheck
        let action = Self.action(request)
        let title = Self.clean(row.title)
        self.title = title
        if case let .permission(spec) = request.interaction {
            let task = Self.clean(spec.action)
            let vendor = Self.clean(spec.vendor)
            let parts = task.localizedCaseInsensitiveContains(vendor) ? [task] : [task, vendor]
            let line = parts.filter { !$0.isEmpty }.joined(separator: " · ")
            fallback = request.blinded || line.isEmpty ? action : line
            prompt = nil
            cacheKey = nil
            return
        }
        let question = Self.detail(request.presentation.question, excluding: [title])
        let summary = Self.detail(row.summary, excluding: [title, question])
        fallback = summary ?? (request.blinded ? action : question ?? action)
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
            case let .buildCheck(spec): append("Checks", spec.checks.map(\.label))
            case let .response(spec):
                append("Hint", [spec.promptHint], excluding: [title, question])
            case let .artifact(spec):
                append("Changes", [spec.whatChanged], excluding: [title])
            case .permission, .subset, .rank, .rate, .unknown: break
            }
            let replies = request.clarifications.compactMap { $0.reply?.text }.map(Self.clean)
            extraLines += replies.filter { !$0.isEmpty }
        }
        let resolvedPrompt = extraLines.isEmpty ? nil : (["Action: \(action)"] + extraLines)
            .joined(separator: "\n")
        prompt = resolvedPrompt
        cacheKey = resolvedPrompt.map { prompt in
            Self.digest([Self.instructions, row.accountId.stringValue, row.id.stringValue,
                         String(row.expectedRevision), title, prompt,
                         row.kind == .buildCheck ? "1" : "0"])
        }
    }

    private static func digest(_ parts: [String]) -> Data {
        var hasher = SHA256()
        for part in parts {
            let bytes = Data(part.utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }
        return Data(hasher.finalize())
    }

    func acceptedSummary(from response: String) -> String? {
        var output = Self.clean(response)
        let prefixes = ["summarize the request:", "summarize:", "summary:"]
        if let prefix = prefixes.first(where: { output.lowercased().hasPrefix($0) }) {
            output = Self.clean(String(output.dropFirst(prefix.count)))
        }
        guard !output.isEmpty, !output.lowercased().hasPrefix("summarize "),
              output.caseInsensitiveCompare(title) != .orderedSame else { return nil }
        if isBuildCheck {
            let phrasedAsCheck = /^(?:check|verify|test|review|confirm)\b|\bwhether\b|\?$/
                .ignoresCase()
            guard output.contains(phrasedAsCheck) else { return nil }
        }
        return output
    }

    private static func clean(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacing(/^(?:[-•*]\s+)+/, with: "").replacing(/\.+$/, with: "")
        let pairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("'", "'"), ("‘", "’")]
        guard line.count > 1, pairs.contains(where: { line.first == $0.0 && line.last == $0.1 })
        else { return line }
        return String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            .replacing(/\.+$/, with: "")
    }

    private static func detail(_ text: String?, excluding duplicates: [String?]) -> String? {
        let line = clean(text ?? "")
        guard !line.isEmpty else { return nil }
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
    private var results: [Data: String] = [:]
    @ObservationIgnored private var holding = false
    @ObservationIgnored private var pending: [Data: String] = [:]
    @ObservationIgnored private var accepted: [Data: String] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?

    func text(
        for row: PendingDecisionSummary,
        request: DecisionRequest?,
        in store: InboxStore
    ) -> String? {
        guard row.section == .toAnswer else { return nil }
        guard let request else {
            return row.kind == .permission ? InboxSummaryInput.spendingAction :
                row.summary ?? InboxSummaryInput.genericAction
        }
        let input = InboxSummaryInput(row, request: request)
        guard let key = input.cacheKey else { return input.fallback }
        return results[key] ?? savedText(key, for: row.id, in: store) ?? input.fallback
    }

    private func savedText(_ key: Data, for id: RequestId, in store: InboxStore) -> String? {
        let saved = store.savedSummaries[id.stringValue]
        return saved?.key == key ? saved?.text : nil
    }

    private func persist(
        _ text: String, _ key: Data, for id: RequestId, in store: InboxStore
    ) async -> Bool {
        guard store.persistSummaries else { return true }
        return await store.engine.saveSummary(CachedSummary(key: key, text: text), for: id) {
            InboxSummaryInput($0, request: $1).cacheKey == key
        }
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
        accepted.removeAll()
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
                for input in inputs {
                    guard !Task.isCancelled, SystemLanguageModel.default.isAvailable else { return }
                    guard let key = input.cacheKey, let prompt = input.prompt else { continue }
                    if let text = accepted[key] ?? savedText(key, for: input.id, in: store) {
                        _ = await persist(text, key, for: input.id, in: store)
                        continue
                    }
                    guard results[key] == nil, pending[key] == nil else { continue }
                    await summarize(input, key: key, prompt: prompt, in: store)
                }
            }
        #endif
    }

    #if canImport(FoundationModels)
        @available(macOS 26.0, iOS 26.0, *)
        private func summarize(
            _ input: InboxSummaryInput, key: Data, prompt: String, in store: InboxStore
        ) async {
            let session = LanguageModelSession(
                model: .default,
                instructions: InboxSummaryInput.instructions
            )
            let acceptedText: String?
            do {
                let response = try await session.respond(to: prompt)
                acceptedText = input.acceptedSummary(from: response.content)
            } catch is CancellationError {
                return
            } catch {
                acceptedText = nil
            }
            guard !Task.isCancelled, SystemLanguageModel.default.isAvailable else { return }
            guard let liveRow = InboxOrdering
                .project(store.cache, freshness: store.freshness)[.toAnswer]
                .first(where: { $0.id == input.id }),
                let current = try? store.request(for: liveRow),
                InboxSummaryInput(liveRow, request: current).cacheKey == key
            else { return }
            if let acceptedText {
                guard await persist(acceptedText, key, for: input.id, in: store),
                      !Task.isCancelled, SystemLanguageModel.default.isAvailable else { return }
                accepted[key] = acceptedText
            }
            let display = acceptedText ?? input.fallback
            if holding {
                pending[key] = display
            } else {
                results[key] = display
            }
        }
    #endif
}
