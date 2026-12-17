import Foundation

public extension DecisionRequest {
    func recoveryLines(_ saved: DraftDocument) -> [String] {
        let notes = SavedNotes(draft: saved)
        var lines: [String] = []
        if studies, !saved.studyFeedback.isEmpty {
            lines.append("Feedback · \(saved.studyFeedback)")
        }
        if let note = saved.generalNote, !note.isEmpty {
            lines.append("Note · \(note)")
        }
        if let question = saved.askBackDraft, !question.isEmpty {
            lines.append("Question · \(question)")
        }
        return lines + interactionLines(notes) + saved.replyAttachments.map(\.filename)
    }

    private var studies: Bool {
        switch interaction {
        case .rank, .rate: true
        default: false
        }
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
        let visual = notes.draft.visualDraft
        var lines: [String] = []
        if let id = visual.map(\.selectedChoiceId) ?? notes.draft.selectedChoiceId {
            let choice = spec.choices.first { $0.id.utf8.elementsEqual(id.utf8) }
            lines.append("Choice · \((current(notes) ? choice?.label : nil) ?? id)")
        }
        let reply = notes.draft.replyText ?? visual?.customResponse ?? notes["response"]
        if !reply.isEmpty {
            lines.append("Reply · \(reply)")
        }
        lines += visual?.scopes ?? notes.draft.scopeExtensions
        if let visual, !visual.pins.isEmpty {
            lines.append("Pins · \(visual.pins.count)")
        }
        if let visual, !visual.candidateNotes.isEmpty {
            lines.append("Image notes · \(visual.candidateNotes.count)")
        }
        return lines
    }

    private func responseLines(_ spec: ResponseSpec, _ notes: SavedNotes) -> [String] {
        var lines: [String] = []
        let reply = notes.draft.replyText ?? notes["response"]
        if !reply.isEmpty {
            lines.append("Reply · \(reply)")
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
            return notes.payloads(BlindStudyEngine.SetEntry.self).enumerated()
                .compactMap { index, saved in
                    let name = blinded ? String(index + 1) : saved.item.itemId
                    return rankResult(saved.entry) { picks in
                        blinded ? "Ranked in revision \(notes.draft.baseRevision)"
                            : picks.joined(separator: ", ")
                    }.map { "Previous set \(name) · \($0)" }
                }
        }
        return spec.sets.enumerated().compactMap { index, set in
            let entry = notes.draft.payload(BlindStudyEngine.SetEntry.self, item: set.id,
                                            digest: set.draftDigest)
            return entry.flatMap { entry in
                rankResult(entry) { picks in
                    let order = set.ordered(picks) ?? picks
                    return order.compactMap { id in
                        set.variants.firstIndex { $0.id.utf8.elementsEqual(id.utf8) }
                            .map { sampleLabel(set.variants[$0], index: $0) }
                    }.joined(separator: ", ")
                }
            }.map { "Set \(index + 1) · \($0)" }
        }
    }

    private func rankResult(
        _ entry: BlindStudyEngine.SetEntry, ordered: ([String]) -> String
    ) -> String? {
        switch entry.exception {
        case .noPreference: "No preference"
        case let .broken(item): "Broken · \(item.reason)"
        case .ordered, nil: entry.picks.isEmpty ? nil : ordered(entry.picks)
        }
    }

    private func rateLines(_ spec: RateSpec, _ notes: SavedNotes) -> [String] {
        guard current(notes) else {
            var replaced = 0
            return notes.payloads(ItemReview.self).compactMap { saved in
                guard let result = rating(saved.entry, scale: []) else { return nil }
                let index = spec.items.firstIndex { item in
                    item.id.utf8.elementsEqual(saved.item.itemId.utf8)
                        && item.attachmentDigest == saved.item.attachmentDigest
                }
                if let index {
                    return "\(sampleLabel(spec.items[index], index: index)) · \(result)"
                }
                replaced += 1
                return "\(blinded ? "Replaced sample \(replaced)" : saved.item.itemId) · \(result)"
            }
        }
        return spec.items.enumerated().compactMap { index, item in
            rating(notes.draft.review(of: item), scale: spec.scale)
                .map { "\(sampleLabel(item, index: index)) · \($0)" }
        }
    }

    private func rating(_ review: ItemReview, scale: [ScaleValue]) -> String? {
        let verdict: String? = switch review.verdict {
        case .skippedNegative: "Skipped as negative"
        case let .broken(reason): "Broken · \(reason)"
        case let .rated(score):
            scale.first { $0.id.utf8.elementsEqual(score.valueId.utf8) }?.label
                ?? "Score · \(score.valueId)"
        case .unrated, nil: nil
        }
        let count = review.notes.count
        let noted = count == 0 ? nil : "\(count) \(count == 1 ? "note" : "notes")"
        let parts = [verdict, noted].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func checkLines(_ spec: BuildCheckSpec, _ notes: SavedNotes) -> [String] {
        let words: [CheckStatus: String] = [.pass: "Pass", .fail: "Fail", .later: "Later"]
        let build = notes.draft.observedBuild
        guard build.hasText else { return [] }
        let saved = notes.payloads(DeviceCheckEngine.CheckEntry.self)
            .filter { $0.entry.build.utf8.elementsEqual(build.utf8) }
        let checks = current(notes) ? spec.checks.map { ($0.id, $0.label) }
            : saved.map { ($0.item.itemId, $0.item.itemId) }
        let engine = DeviceCheckEngine(spec: spec, document: notes.draft)
        return ["Build tested · \(build)"] + checks.compactMap { id, label in
            let result = engine.result(for: id, build: build)
            let shot = result.screenshot == nil ? nil : "Screenshot"
            let parts = [words[result.status], result.note, shot].compactMap(\.self)
                .filter { !$0.isEmpty }
            return parts.isEmpty ? nil : ([label] + parts).joined(separator: " · ")
        }
    }
}

private struct SavedNotes {
    let draft: DraftDocument

    subscript(_ key: String) -> String {
        draft.items.first { $0.itemId.utf8.elementsEqual(key.utf8) }?.note ?? ""
    }

    func payloads<T: Decodable>(_: T.Type) -> [(item: ItemDraft, entry: T)] {
        draft.items.compactMap { item in
            draft.payload(T.self, item: item.itemId, digest: item.attachmentDigest)
                .map { (item, $0) }
        }
    }
}
