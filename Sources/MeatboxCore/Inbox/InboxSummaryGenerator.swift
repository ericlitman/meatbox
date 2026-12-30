import Foundation
import Observation
#if canImport(FoundationModels)
    import FoundationModels
#endif

public struct InboxSummaryInput: Equatable, Sendable {
    static let spendingAction = "Review the spending request"
    static let genericAction = "Review the request"
    static let instructions = """
    Rewrite the choice request as one short plain-English sentence stating what to decide and \
    naming every option verbatim. Use only words from the question and options plus ordinary \
    linking words such as decide, choose, whether, between, or, and, for, to, and the. Do not \
    add details, pick an option, include prices, or start with "You are asked to", "Summary", \
    or "Summarize". Return only the sentence.
    """

    let account: AccountId
    let id: RequestId
    let revision: UInt32
    let title: String
    let prompt: String?
    let fallback: String
    let cacheKey: Data?
    private let choiceOptions: [SummaryGrounding.ChoiceOption]
    private let allowedWords: Set<String>

    init(_ row: PendingDecisionSummary, request: DecisionRequest) {
        account = row.accountId
        id = row.id
        revision = row.expectedRevision
        let action = Self.action(request)
        let title = SummaryGrounding.singleLine(row.title)
        self.title = title
        if case let .permission(spec) = request.interaction {
            fallback = SummaryGrounding.permissionFallback(
                spec, blinded: request.blinded, action: action
            )
            prompt = nil
            cacheKey = nil
            choiceOptions = []
            allowedWords = []
            return
        }
        if request.blinded {
            fallback = action
            prompt = nil
            cacheKey = nil
            choiceOptions = []
            allowedWords = []
            return
        }
        fallback = SummaryGrounding.groundedFallback(
            title: title,
            candidates: [request.presentation.question, request.presentation.lead, row.summary],
            action: action
        )
        let model = SummaryGrounding.choiceModel(
            row: row, request: request, title: title, instructions: Self.instructions
        )
        prompt = model?.prompt
        cacheKey = model?.cacheKey
        choiceOptions = model?.options ?? []
        allowedWords = model?.allowedWords ?? []
    }

    func resolvedSummary(modelOutput: String?) -> String {
        if let modelOutput, let accepted = acceptedSummary(from: modelOutput) {
            return accepted
        }
        return fallback
    }

    func acceptedSummary(from response: String) -> String? {
        guard prompt != nil, !choiceOptions.isEmpty else { return nil }
        let output = SummaryGrounding.clean(response)
        guard !output.isEmpty,
              !SummaryGrounding.duplicates(output, title),
              !SummaryGrounding.hasMetaPrefix(output),
              SummaryGrounding.fitsThreeLines(output) else { return nil }
        let outputTokens = SummaryGrounding.tokens(in: output)
        guard !outputTokens.isEmpty else { return nil }
        let outputWords = outputTokens.map(\.word)
        guard SummaryGrounding.namesEveryOption(
            choiceOptions, in: output, outputWords: outputWords
        ),
            SummaryGrounding.isGrounded(outputTokens, allowedWords: allowedWords)
        else { return nil }
        return output
    }

    public enum StudyUnit {
        case items
        case sets(blind: Bool)
    }

    public static func studyCountText(_ count: Int, unit: StudyUnit) -> String {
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
public final class InboxRowSummaries {
    public init() {}

    @ObservationIgnored
    private var scheduler = InboxSummaryScheduler<ObjectIdentifier, InboxSummaryInput, Data>()
    @ObservationIgnored private var worker: Task<Void, Never>?

    private struct SummaryKey: Hashable {
        let store: ObjectIdentifier
        let digest: Data
    }

    @ObservationIgnored
    private var waiters: [SummaryKey: [UUID: CheckedContinuation<Void, Never>]] = [:]

    public enum Outcome: String, Sendable {
        case ready, unavailable, failed, cancelled
    }

    @discardableResult
    public func waitUntilReady(
        for id: RequestId, in store: InboxStore, single: Bool = false
    ) async -> Outcome {
        let inputs = inputs(in: store, unfiltered: true, only: single ? id : nil)
        guard let input = inputs.first(where: { $0.id == id }), input.prompt != nil,
              let key = input.cacheKey else { return .unavailable }
        if savedText(key, for: id, in: store) != nil || scheduler.acceptedText(for: key) != nil {
            return .ready
        }
        guard !Task.isCancelled else { return .cancelled }
        guard !scheduler.hasResult(for: key) else { return .failed }
        let target = SummaryKey(store: ObjectIdentifier(store), digest: key)
        let token = UUID()
        update(inputs, in: store)
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiters[target, default: [:]][token] = $0 }
        } onCancel: {
            Task { @MainActor in
                if single {
                    self.worker?.cancel()
                }
                self.waiters[target]?.removeValue(forKey: token)?.resume()
                if self.waiters[target]?.isEmpty == true {
                    self.waiters[target] = nil
                }
            }
        }
        guard !Task.isCancelled else { return .cancelled }
        return scheduler.acceptedText(for: key) == nil ? .failed : .ready
    }

    private func finish(_ key: SummaryKey) {
        guard let pending = waiters.removeValue(forKey: key) else { return }
        for waiter in pending.values {
            waiter.resume()
        }
    }

    private var results: [Data: String] {
        access(keyPath: \.results)
        return scheduler.results
    }

    public func text(
        for row: PendingDecisionSummary,
        request: DecisionRequest?,
        in store: InboxStore
    ) -> String? {
        guard row.section == .toAnswer else { return nil }
        guard let request else {
            guard row.kind != .permission else { return InboxSummaryInput.spendingAction }
            return SummaryGrounding.groundedFallback(
                title: row.title,
                candidates: [row.summary],
                action: InboxSummaryInput.genericAction
            )
        }
        let input = InboxSummaryInput(row, request: request)
        guard let key = input.cacheKey else { return input.fallback }
        let observed = results[key]
        return scheduler.acceptedText(for: key) ?? savedText(key, for: row.id, in: store)
            ?? observed ?? input.fallback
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

    public func setHolding(_ held: Bool) {
        guard !held, scheduler.hasPending else {
            scheduler.setHolding(held)
            return
        }
        withMutation(keyPath: \.results) {
            scheduler.setHolding(false)
        }
    }

    public func clear() {
        for key in waiters.keys {
            finish(key)
        }
        worker?.cancel()
        withMutation(keyPath: \.results) { scheduler.clear() }
    }

    public func inputs(
        in store: InboxStore, unfiltered: Bool = false, only id: RequestId? = nil
    ) -> [InboxSummaryInput] {
        #if canImport(FoundationModels)
            let rows = (unfiltered ? store.unfilteredProjection : store.projection)[.toAnswer]
            if #available(macOS 26.0, iOS 26.0, *), SystemLanguageModel.default.isAvailable {
                return rows.compactMap { row in
                    guard id == nil || row.id == id,
                          let request = try? store.request(for: row) else { return nil }
                    let input = InboxSummaryInput(row, request: request)
                    return input.prompt != nil && input.cacheKey != nil ? input : nil
                }
            }
        #endif
        return []
    }

    public func update(_ inputs: [InboxSummaryInput], in store: InboxStore) {
        #if canImport(FoundationModels)
            guard #available(macOS 26.0, iOS 26.0, *) else { return }
            let identity = ObjectIdentifier(store)
            for key in waiters.keys {
                let present = inputs.contains { $0.cacheKey == key.digest }
                if key.store != identity || !present {
                    finish(key)
                }
            }
            switch scheduler.schedule(inputs, in: identity) {
            case .keep:
                return
            case .cancel:
                worker?.cancel()
            case let .start(token):
                let previous = worker
                previous?.cancel()
                worker = Task(priority: .utility) {
                    await previous?.value
                    let completed = await run(inputs, in: store, token: token)
                    if scheduler.isActive(token), !SystemLanguageModel.default.isAvailable {
                        for key in waiters.keys {
                            finish(key)
                        }
                    }
                    scheduler.finish(token: token, completed: completed)
                }
            }
        #endif
    }

    #if canImport(FoundationModels)
        @available(macOS 26.0, iOS 26.0, *)
        private func run(
            _ inputs: [InboxSummaryInput], in store: InboxStore, token: UInt64
        ) async -> Bool {
            for input in inputs {
                guard !Task.isCancelled, scheduler.isActive(token),
                      SystemLanguageModel.default.isAvailable else { return false }
                guard let key = input.cacheKey, let prompt = input.prompt else { continue }
                defer {
                    if scheduler.isActive(token) {
                        finish(SummaryKey(store: ObjectIdentifier(store), digest: key))
                    }
                }
                let cached = scheduler.acceptedText(for: key)
                    ?? savedText(key, for: input.id, in: store)
                if let text = cached {
                    _ = await persist(text, key, for: input.id, in: store)
                    continue
                }
                guard !scheduler.hasResult(for: key) else { continue }
                await summarize(input, key: key, prompt: prompt, in: store, token: token)
            }
            return !Task.isCancelled && scheduler.isActive(token) &&
                SystemLanguageModel.default.isAvailable &&
                inputs.allSatisfy { input in
                    guard let key = input.cacheKey, input.prompt != nil else { return true }
                    return scheduler.hasResult(for: key) ||
                        scheduler.acceptedText(for: key) != nil ||
                        savedText(key, for: input.id, in: store) != nil
                }
        }

        @available(macOS 26.0, iOS 26.0, *)
        private func summarize(
            _ input: InboxSummaryInput, key: Data, prompt: String, in store: InboxStore,
            token: UInt64
        ) async {
            let session = LanguageModelSession(
                model: .default,
                instructions: InboxSummaryInput.instructions
            )
            let acceptedText: String?
            do {
                let response = try await session.respond(to: prompt)
                acceptedText = input.acceptedSummary(from: response.content)
            } catch {
                acceptedText = nil
            }
            guard !Task.isCancelled, scheduler.isActive(token),
                  SystemLanguageModel.default.isAvailable,
                  let liveRow = store.unfilteredProjection[.toAnswer]
                  .first(where: { $0.id == input.id }),
                  let current = try? store.request(for: liveRow),
                  InboxSummaryInput(liveRow, request: current).cacheKey == key
            else { return }
            if let acceptedText {
                guard await persist(acceptedText, key, for: input.id, in: store),
                      !Task.isCancelled, scheduler.isActive(token),
                      SystemLanguageModel.default.isAvailable else { return }
            }
            let display = acceptedText ?? input.fallback
            _ = publish(display, accepted: acceptedText, for: key, token: token)
        }

        @available(macOS 26.0, iOS 26.0, *)
        private func publish(
            _ display: String, accepted: String?, for key: Data, token: UInt64
        ) -> Bool {
            guard scheduler.isActive(token) else { return false }
            if scheduler.holding {
                return scheduler.publish(display, accepted: accepted, for: key, token: token)
            }
            return withMutation(keyPath: \.results) {
                scheduler.publish(display, accepted: accepted, for: key, token: token)
            }
        }
    #endif
}
