import MeatboxCore

extension MacSelections {
    func summary(for request: DecisionRequest, revision: UInt32) -> [String] {
        let labels = SpecLabels(request).previous
        func pairs<Value>(
            _ values: [ExactStringKey: Value],
            _ name: (ExactStringKey) -> String?,
            _ text: (ExactStringKey, Value) -> String?
        ) -> [String] {
            values.sorted { ExactStringKey.precedes($0.key, $1.key) }.compactMap { key, value in
                guard let label = name(key), let detail = text(key, value) else { return nil }
                return "\(label): \(detail)"
            }
        }
        func labeled(_ label: String, _ keys: Set<ExactStringKey>) -> [String] {
            keys.sorted(by: ExactStringKey.precedes).compactMap(labels.set)
                .map { "\(label): \($0)" }
        }
        let chosen = subset.sorted(by: ExactStringKey.precedes).map(\.rawValue)
        let text = [custom, chosen.joined(separator: ", "), feedback, observedBuild]
        let flags = [wrapUp ? "Wrap up" : "", stopEarly ? "Stopped early" : ""]
        let ranked: [String] = if labels.blinded {
            orders.isEmpty ? [] : ["Ranking saved for revision \(revision)"]
        } else {
            pairs(orders, labels.set) { set, order in
                order.compactMap { labels.sample($0, in: set) }.joined(separator: ", ")
            }
        }
        let rated = pairs(ratings, { labels.sample($0) }, { labels.rating($1) })
        let subject = { (key: ExactStringKey) in
            broken.contains(key) ? labels.set(key) : labels.subject(key)
        }
        let studies = ranked + labeled("No preference", noPreference) + labeled("Broken", broken)
            + rated + pairs(reasons, subject) { $1 }
        let checked = pairs(checks, labels.check) { $1.rawValue }
            + pairs(notes, labels.check) { $1 }
        let result = [disposition?.rawValue ?? ""]
        return (text + flags + studies + checked + result).filter { !$0.isEmpty }
    }
}

extension DecisionRequest {
    var supplementary: [Attachment] {
        let attachments = evidence.attachments
        let samples: [StudyItem] = switch interaction {
        case let .rank(spec): spec.sets.flatMap(\.variants)
        case let .rate(spec): spec.items
        default: []
        }
        let inline = Set(samples.flatMap { sample in
            let transcript = attachments.first { $0.id == sample.attachmentId }?
                .transcriptAttachmentId
            return [sample.attachmentId] + (transcript.map { [$0] } ?? [])
        })
        return attachments.filter { !inline.contains($0.id) && (!blinded || $0.blindSafe) }
    }
}

struct SpecLabels {
    private struct Sample {
        let set: ExactStringKey?
        let id: ExactStringKey
        let digest: ContentDigest
        let label: String
    }

    private static let replacedSample = "Previous sample"
    private static let replacedSet = "Previous set"
    let blinded: Bool
    private var retired = false
    private var sets: [ExactStringKey: String] = [:]
    private var samples: [Sample] = []
    private var choices: [ExactStringKey: String] = [:]
    private var scale: [ExactStringKey: String] = [:]
    private var checks: [ExactStringKey: String] = [:]

    init(_ request: DecisionRequest) {
        blinded = request.blinded
        switch request.interaction {
        case let .choice(spec):
            for choice in spec.choices where choices[ExactStringKey(choice.id)] == nil {
                choices[ExactStringKey(choice.id)] = choice.label
            }
        case let .rank(spec):
            for (index, set) in spec.sets.enumerated() {
                let key = ExactStringKey(set.id)
                sets[key] = sets[key] ?? "Set \(index + 1)"
                samples += set.variants.enumerated().map { position, item in
                    sample(item, in: key, position: position)
                }
            }
        case let .rate(spec):
            samples = spec.items.enumerated().map { sample($1, in: nil, position: $0) }
            for value in spec.scale where scale[ExactStringKey(value.id)] == nil {
                scale[ExactStringKey(value.id)] = value.label
            }
        case let .buildCheck(spec):
            for check in spec.checks where checks[ExactStringKey(check.id)] == nil {
                checks[ExactStringKey(check.id)] = check.label
            }
        default: break
        }
    }

    private func sample(_ item: StudyItem, in set: ExactStringKey?, position: Int) -> Sample {
        Sample(set: set, id: ExactStringKey(item.id), digest: item.attachmentDigest,
               label: blinded ? "Sample \(position + 1)" : item.displayLabel)
    }

    var previous: Self {
        var copy = self
        copy.retired = blinded
        return copy
    }

    private func fallback(_ key: ExactStringKey) -> String? {
        blinded ? nil : key.rawValue
    }

    func set(_ key: ExactStringKey) -> String? {
        guard !retired else { return Self.replacedSet }
        return sets[key] ?? fallback(key)
    }

    func sample(_ key: ExactStringKey, in set: ExactStringKey? = nil) -> String? {
        guard !retired else { return Self.replacedSample }
        let match = samples.first { $0.id == key && (set == nil || $0.set == set) }
        return match?.label ?? fallback(key)
    }

    func subject(_ key: ExactStringKey) -> String? {
        sets[key] == nil ? sample(key) : set(key)
    }

    func item(_ draft: ItemDraft) -> String {
        let key = ExactStringKey(draft.itemId)
        let digest = draft.attachmentDigest
        guard !retired,
              let match = samples.first(where: { $0.id == key && $0.digest == digest })
        else {
            return blinded ? Self.replacedSample : key.rawValue
        }
        guard let set = match.set, let name = sets[set] else { return match.label }
        return "\(name) · \(match.label)"
    }

    func choice(_ id: String) -> String? {
        let key = ExactStringKey(id)
        return choices[key] ?? fallback(key)
    }

    func rating(_ choice: MacSelections.RatingChoice) -> String {
        guard case let .score(value) = choice else { return choice.label }
        return scale[value] ?? value.rawValue
    }

    func score(_ id: String) -> String {
        scale[ExactStringKey(id)] ?? id
    }

    func check(_ key: ExactStringKey) -> String? {
        checks[key] ?? fallback(key)
    }
}
