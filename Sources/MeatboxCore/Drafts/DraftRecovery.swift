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
        if notes["earlyStop"] == "yes" || !feedback.isEmpty {
            lines.append(feedback.isEmpty ? "Stopped early" : "Stopped early · \(feedback)")
        }
        return lines
    }

    private func interactionLines(_ notes: SavedNotes) -> [String] {
        let scopes = notes.draft.scopeExtensions
        switch interaction {
        case let .choice(spec): return choiceLines(spec, notes)
        case let .response(spec): return responseLines(spec, notes)
        case .subset: return scopes.isEmpty ? [] : ["\(scopes.count) selected for recheck"]
        case let .rank(spec): return rankLines(spec, notes)
        case let .rate(spec): return rateLines(spec, notes)
        case let .buildCheck(spec): return checkLines(spec, notes)
        case .artifact, .permission, .unknown: return []
        }
    }

    private func choiceLines(_ spec: ChoiceSpec, _ notes: SavedNotes) -> [String] {
        var lines: [String] = []
        if let id = notes.draft.selectedChoiceId {
            let label = spec.choices.first { $0.id.utf8.elementsEqual(id.utf8) }?.label ?? id
            lines.append("Choice · \(label)")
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

    private func sampleLabel(_ item: StudyItem, index: Int) -> String {
        blinded ? "Sample \(index + 1)" : item.displayLabel
    }

    private func rankLines(_ spec: RankSpec, _ notes: SavedNotes) -> [String] {
        spec.sets.enumerated().compactMap { index, set in
            let result: String
            let reason = notes["reason:\(set.id)"]
            if notes["tie:\(set.id)"] == "yes" {
                result = "No preference"
            } else if notes["broken:\(set.id)"] == "yes" {
                result = reason.isEmpty ? "Broken" : "Broken · \(reason)"
            } else {
                let order = notes["rank:\(set.id)"]
                let ids = (try? JSONDecoder().decode([String].self, from: Data(order.utf8))) ?? []
                guard !ids.isEmpty else { return nil }
                let revision = notes.draft.baseRevision
                guard revision == self.revision.revision else {
                    return "Set \(index + 1) · ranking saved for revision \(revision)"
                }
                result = ids.compactMap { id in
                    set.variants.firstIndex { $0.id.utf8.elementsEqual(id.utf8) }
                        .map { sampleLabel(set.variants[$0], index: $0) }
                }.joined(separator: ", ")
            }
            return "Set \(index + 1) · \(result)"
        }
    }

    private func rateLines(_ spec: RateSpec, _ notes: SavedNotes) -> [String] {
        spec.items.enumerated().compactMap { index, item in
            let choice = notes.draft.item("rating:\(item.id)", digest: item.attachmentDigest)?
                .note ?? ""
            let reason = notes.draft.item("reason:\(item.id)", digest: item.attachmentDigest)?
                .note ?? ""
            let result: String? = switch choice {
            case "skip": "Skipped as negative"
            case "broken": reason.isEmpty ? "Broken" : "Broken · \(reason)"
            default: StudyRating.score(choice).flatMap { id in
                    spec.scale.first { $0.id.utf8.elementsEqual(id.utf8) }?.label
                }
            }
            return result.map { "\(sampleLabel(item, index: index)) · \($0)" }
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
        for check in spec.checks {
            let parts = [words[notes["check:\(check.id)"]], notes["note:\(check.id)"]]
                .compactMap(\.self).filter { !$0.isEmpty }
            if !parts.isEmpty {
                lines.append(([check.label] + parts).joined(separator: " · "))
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
}
