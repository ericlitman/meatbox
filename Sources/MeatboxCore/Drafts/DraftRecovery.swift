import Foundation

public enum StudyRating {
    public static func score(_ choice: String) -> String? {
        guard choice.unicodeScalars.first == "#" else { return nil }
        return String(choice.unicodeScalars.dropFirst())
    }
}

public extension DecisionRequest {
    func recoveryLines(_ saved: DraftDocument) -> [String] {
        let notes = SavedNotes(draft: saved)
        var lines: [String] = []
        if let note = saved.generalNote, !note.isEmpty {
            lines.append("Note · \(note)")
        }
        if let question = saved.askBackDraft, !question.isEmpty {
            lines.append("Question · \(question)")
        }
        lines += interactionLines(notes)
        let feedback = notes["feedback"]
        let heading = notes["earlyStop"] == "yes" ? "Stopped early" : "Feedback"
        if heading == "Stopped early" || !feedback.isEmpty {
            lines.append(feedback.isEmpty ? heading : "\(heading) · \(feedback)")
        }
        return lines
    }

    private func interactionLines(_ notes: SavedNotes) -> [String] {
        let scopes = notes.draft.scopeExtensions
        switch interaction {
        case let .choice(spec): return choiceLines(spec, notes)
        case let .response(spec): return responseLines(spec, notes)
        case let .subset(spec): return scopes.map { id in
                let item = spec.items.first { $0.id.utf8.elementsEqual(id.utf8) }
                let paths = current(notes) ? item?.paths ?? [] : []
                return "Recheck · \(paths.isEmpty ? id : paths.joined(separator: ", "))"
            }
        case let .rank(spec): return rankLines(spec, notes)
        case let .rate(spec): return rateLines(spec, notes)
        case let .buildCheck(spec): return checkLines(spec, notes)
        case .artifact, .permission, .unknown: return []
        }
    }

    private func choiceLines(_ spec: ChoiceSpec, _ notes: SavedNotes) -> [String] {
        var lines: [String] = []
        if let id = notes.draft.selectedChoiceId {
            let choice = spec.choices.first { $0.id.utf8.elementsEqual(id.utf8) }
            lines.append("Choice · \((current(notes) ? choice?.label : nil) ?? id)")
        }
        if !notes["response"].isEmpty {
            lines.append("Reply · \(notes["response"])")
        }
        return lines + notes.draft.scopeExtensions.map { "Also include · \($0)" }
    }

    private func responseLines(_ spec: ResponseSpec, _ notes: SavedNotes) -> [String] {
        var lines: [String] = []
        if !notes["response"].isEmpty {
            lines.append("Reply · \(notes["response"])")
        }
        if spec.allowWrapUp == true, notes["wrapUp"] == "yes" {
            lines.append("Wrap up")
        }
        return lines
    }

    private func current(_ notes: SavedNotes) -> Bool {
        notes.draft.baseRevision == revision.revision
    }

    private func sampleLabel(_ item: StudyItem, index: Int) -> String {
        blinded ? "Sample \(index + 1)" : item.displayLabel
    }

    private func rankLines(_ spec: RankSpec, _ notes: SavedNotes) -> [String] {
        guard current(notes) else {
            return notes.ids(after: ["tie:", "broken:", "rank:"]).enumerated()
                .compactMap { index, id in
                    rankResult(id, notes) { ids in
                        blinded ? "Ranked in revision \(notes.draft.baseRevision)"
                            : ids.joined(separator: ", ")
                    }.map { "Previous set \(blinded ? String(index + 1) : id) · \($0)" }
                }
        }
        return spec.sets.enumerated().compactMap { index, set in
            rankResult(set.id, notes) { ids in
                set.completed(ids).compactMap { id in
                    set.variants.firstIndex { $0.id.utf8.elementsEqual(id.utf8) }
                        .map { sampleLabel(set.variants[$0], index: $0) }
                }.joined(separator: ", ")
            }.map { "Set \(index + 1) · \($0)" }
        }
    }

    private func rankResult(
        _ id: String, _ notes: SavedNotes, ordered: ([String]) -> String
    ) -> String? {
        let reason = notes["reason:\(id)"]
        if notes["tie:\(id)"] == "yes" {
            return "No preference"
        }
        if notes["broken:\(id)"] == "yes" {
            return reason.isEmpty ? "Broken" : "Broken · \(reason)"
        }
        let order = notes["rank:\(id)"]
        let ids = (try? JSONDecoder().decode([String].self, from: Data(order.utf8))) ?? []
        return ids.isEmpty ? nil : ordered(ids)
    }

    private func rateLines(_ spec: RateSpec, _ notes: SavedNotes) -> [String] {
        guard current(notes) else {
            var replaced = 0
            return notes.entries(after: ["rating:", "reason:"]).compactMap { id, digest in
                let saved = { (field: String) in
                    notes.draft.item("\(field):\(id)", digest: digest)?.note ?? ""
                }
                guard let result = rating(saved("rating"), reason: saved("reason"))
                else { return nil }
                let index = spec.items.firstIndex { item in
                    item.id.utf8.elementsEqual(id.utf8) && item.attachmentDigest == digest
                }
                if let index {
                    return "\(sampleLabel(spec.items[index], index: index)) · \(result)"
                }
                replaced += 1
                return "\(blinded ? "Replaced sample \(replaced)" : id) · \(result)"
            }
        }
        return spec.items.enumerated().compactMap { index, item in
            let choice = notes.draft.item("rating:\(item.id)", digest: item.attachmentDigest)?
                .note ?? ""
            let reason = notes.draft.item("reason:\(item.id)", digest: item.attachmentDigest)?
                .note ?? ""
            return rating(choice, reason: reason, scale: spec.scale)
                .map { "\(sampleLabel(item, index: index)) · \($0)" }
        }
    }

    private func rating(_ choice: String, reason: String, scale: [ScaleValue] = []) -> String? {
        switch choice {
        case "skip": "Skipped as negative"
        case "broken": reason.isEmpty ? "Broken" : "Broken · \(reason)"
        default: StudyRating.score(choice).map { id in
                scale.first { $0.id.utf8.elementsEqual(id.utf8) }?.label ?? "Score · \(id)"
            }
        }
    }

    private func checkLines(_ spec: BuildCheckSpec, _ notes: SavedNotes) -> [String] {
        let words = ["pass": "Pass", "fail": "Fail", "later": "Later"]
        let verdicts = ["approved": "Approve build", "rejected": "Reject build",
                        "needsChanges": "Needs changes", "later": "Later"]
        var lines: [String] = []
        if !notes["observedBuild"].isEmpty {
            lines.append("Build tested · \(notes["observedBuild"])")
        }
        let checks = current(notes) ? spec.checks.map { ($0.id, $0.label) }
            : notes.ids(after: ["check:", "note:"]).map { ($0, $0) }
        for (id, label) in checks {
            let parts = [words[notes["check:\(id)"]], notes["note:\(id)"]]
                .compactMap(\.self).filter { !$0.isEmpty }
            if !parts.isEmpty {
                lines.append(([label] + parts).joined(separator: " · "))
            }
        }
        if let verdict = verdicts[notes["disposition"]] {
            lines.append("Verdict · \(verdict)")
        }
        return lines
    }
}

private struct SavedNotes {
    let draft: DraftDocument

    subscript(_ key: String) -> String {
        draft.items.first { $0.itemId.utf8.elementsEqual(key.utf8) }?.note ?? ""
    }

    func ids(after prefixes: [String]) -> [String] {
        var seen: Set<String> = []
        return entries(after: prefixes).map(\.id).filter { seen.insert($0).inserted }
    }

    func entries(after prefixes: [String]) -> [(id: String, digest: ContentDigest)] {
        var seen: Set<[String]> = []
        return draft.items.compactMap { item in
            let id = prefixes.lazy.compactMap { prefix in
                item.itemId.hasPrefix(prefix) ? String(item.itemId.dropFirst(prefix.count)) : nil
            }.first
            return id.flatMap { id in
                seen.insert([id, item.attachmentDigest.stringValue]).inserted
                    ? (id, item.attachmentDigest) : nil
            }
        }
    }
}

public extension RankSet {
    func completed(_ picks: [String]) -> [String] {
        guard picks.count == variants.count - 1 else { return picks }
        let remaining = variants.map(\.id).filter { !picks.contains($0) }
        if variants.count == 3 {
            return Array(picks.prefix(1)) + remaining + Array(picks.suffix(1))
        }
        return picks + remaining
    }
}
