import Foundation

extension String {
    var hasText: Bool {
        unicodeScalars.contains { !$0.properties.isWhitespace }
    }
}

extension [String] {
    func validSubset(of options: [String]) -> Bool {
        let ids = Set(map { Data($0.utf8) })
        return allSatisfy(\.hasText) && count == ids.count
            && ids.isSubset(of: options.map { Data($0.utf8) })
    }
}

extension PermissionSpec {
    func withinCap(_ cap: MoneyAmount) -> Bool {
        guard cap.currency == totalCap.currency else { return false }
        let total = totalCap.amount
        let product = UInt128(cap.amount.unscaled) * UInt128(quantity)
        if total.unscaled == 0 || product == 0 {
            return total.unscaled == 0
        }
        let left = String(total.unscaled) + String(repeating: "0", count: Int(cap.amount.scale))
        let right = String(product) + String(repeating: "0", count: Int(total.scale))
        return (left.count, left) <= (right.count, right)
    }

    func matches(_ echo: Approval) -> Bool {
        batchId.utf8.elementsEqual(echo.batchId.utf8) && batchRevision == echo.batchRevision
            && batchDigest == echo.batchDigest && totalCap == echo.totalCap
            && totalCap.amount.scale == echo.totalCap.amount.scale
    }
}

extension Evidence {
    func digest(for id: AttachmentId?) -> ContentDigest? {
        guard case let .present(media) = attachments.first(where: { $0.id == id })?.availability
        else { return nil }
        return media.digest
    }

    func transcriptIssues(blind: Bool) -> [ValidationIssue] {
        attachments.enumerated().compactMap { index, item in
            guard let id = item.transcriptAttachmentId else { return nil }
            let path = "/evidence/attachments/\(index)/transcriptAttachmentId"
            guard id != item.id, let transcript = attachments.first(where: { $0.id == id }),
                  digest(for: id) != nil
            else {
                return ValidationIssue("missing_evidence", path, "Invalid transcript.",
                                       "Reference a different attachment.")
            }
            if blind, !transcript.blindSafe {
                return ValidationIssue("unsafe_blind_evidence", path, "Unsafe evidence.",
                                       "Use blind-safe evidence.")
            }
            return nil
        }
    }
}

extension ChoiceSpec {
    public func candidate(_ id: String) -> Choice? {
        choices.first { $0.id.utf8.elementsEqual(id.utf8) }
    }

    private func acceptsAnnotations(_ answer: ChoiceAnswer, evidence: Evidence) -> Bool {
        let pairs = comparisonManifest?.pairs.map(\.id) ?? []
        guard (answer.flaggedPairIds ?? []).validSubset(of: pairs) else { return false }
        for pin in answer.pins ?? [] {
            guard candidate(pin.candidateId)?.attachmentIds.contains(pin.attachmentId) == true,
                  evidence.digest(for: pin.attachmentId) == pin.attachmentDigest,
                  pin.note?.hasText != false else { return false }
        }
        return (answer.candidateNotes ?? []).allSatisfy { note in
            guard note.text.hasText, let choice = candidate(note.candidateId) else { return false }
            return choice.attachmentIds
                .contains { evidence.digest(for: $0) == note.attachmentDigest }
        }
    }

    func evidenceIssues(_ evidence: Evidence) -> [ValidationIssue] {
        var issues = [ValidationIssue]()
        if let ids = comparisonManifest?.pairs.map(\.id), !ids.validSubset(of: ids) {
            issues.append(ValidationIssue("invalid_pairs", "/interaction/comparisonManifest/pairs",
                                          "Invalid pairs.", "Supply distinct pair IDs."))
        }
        let fullCoverage = choices.contains { $0.requiresFullCoverage == true }
        if fullCoverage, comparisonManifest == nil {
            issues.append(ValidationIssue("incomplete_baseline", "/interaction/comparisonManifest",
                                          "Missing comparison pairs.",
                                          "Declare the pairs that full coverage requires."))
        }
        let paired = (comparisonManifest?.pairs ?? []).flatMap {
            [$0.beforeAttachmentId, $0.afterAttachmentId]
        }
        for (index, choice) in choices.enumerated() {
            for (offset, key) in choice.attachmentIds.enumerated() {
                let declared = evidence.attachments.contains { $0.id == key }
                let present = evidence.digest(for: key) != nil
                let path = "/interaction/choices/\(index)/attachmentIds/\(offset)"
                if !(paired.contains(key) ? declared : present) {
                    issues.append(ValidationIssue("missing_evidence", path, "Missing evidence.",
                                                  "Supply the matching media."))
                }
            }
        }
        return issues
    }

    func answerIssues(_ answer: ChoiceAnswer, evidence: Evidence) -> [ValidationIssue] {
        let missing = noteRequired == true && answer.note?.hasText != true
        if missing, answer.selectedChoiceId != nil {
            return [ValidationIssue("note_required", "/answer/note", "Note required.",
                                    "Include a note with the selected choice.")]
        }
        return accepts(answer, evidence: evidence) ? [] : [ContractCompatibility.invalidAnswer]
    }

    func accepts(_ answer: ChoiceAnswer, evidence: Evidence) -> Bool {
        guard answer.scopes.validSubset(of: optionalScopes),
              acceptsAnnotations(answer, evidence: evidence) else { return false }
        guard answer.note?.hasText != false,
              noteRequired != true || answer.selectedChoiceId == nil || answer.note != nil
        else { return false }
        switch (answer.selectedChoiceId, answer.customResponse) {
        case let (id?, nil): return [id].validSubset(of: choices.map(\.id))
        case let (nil, text?): return allowCustomResponse && text.hasText && answer.note == nil
        default: return false
        }
    }
}

extension [StudyItem] {
    func accepts(_ notes: [MediaItemNote]?) -> Bool {
        (notes ?? []).allSatisfy { note in
            note.text.hasText && contains {
                $0.id.utf8.elementsEqual(note.itemId.utf8)
                    && $0.attachmentDigest == note.attachmentDigest
            }
        }
    }
}

extension RankSpec {
    func accepts(_ result: RankingResult) -> Bool {
        let rankings: [Ranking]
        switch result {
        case let .complete(value) where value.rankings.count == sets.count:
            rankings = value.rankings
        case let .earlyStop(value) where completion == .allowEarlyStop && value.feedback.hasText:
            rankings = value.observations
        default: return false
        }
        return rankings.map(\.setId).validSubset(of: sets.map(\.id)) && rankings.allSatisfy { row in
            guard let set = sets.first(where: { $0.id.utf8.elementsEqual(row.setId.utf8) })
            else { return false }
            guard case let .ordered(order) = row.preference else { return permits(row.preference) }
            return order.variantIds.count == set.variants.count
                && order.variantIds.validSubset(of: set.variants.map(\.id))
        }
    }

    func permits(_ exception: Preference) -> Bool {
        switch exception {
        case .noPreference: allowNoPreference
        case let .broken(item): permittedExceptions.contains("broken") && item.reason.hasText
        case .ordered: false
        }
    }
}

extension RateSpec {
    func accepts(_ result: RatingResult) -> Bool {
        let ratings: [Rating]
        switch result {
        case let .complete(value) where completion != .all || value.ratings.count == items.count:
            ratings = value.ratings
        case let .earlyStop(value) where completion == .allowEarlyStop && value.feedback.hasText:
            ratings = value.observations
        default: return false
        }
        return ratings.map(\.itemId).validSubset(of: items.map(\.id)) && ratings.allSatisfy { row in
            switch row.evaluation {
            case .skippedNegative: allowNegativeSkip
            case let .broken(item): permittedExceptions.contains("broken") && item.reason.hasText
            case let .rated(score): [score.valueId].validSubset(of: scale.map(\.id))
            }
        }
    }
}

extension BuildCheckSpec {
    public var appLink: URL? {
        guard let appLinkUrl, Self.validAppLink(appLinkUrl) else { return nil }
        return URL(string: appLinkUrl)
    }

    static func validAppLink(_ link: String) -> Bool {
        guard let url = URLComponents(string: link, encodingInvalidCharacters: false),
              ["https", "itms-beta"].contains(url.scheme?.lowercased()),
              url.host?.isEmpty == false,
              let start = link.range(of: "://")?.upperBound else { return false }
        let authority = link[start...].prefix { !"/?#".contains($0) }
        guard !authority.contains("@") else { return false }
        guard !authority.hasSuffix("]"),
              let colon = authority.lastIndex(of: ":") else { return true }
        let port = authority[authority.index(after: colon)...]
        return port.utf8.allSatisfy { (0x30 ... 0x39).contains($0) } && UInt16(port) != nil
    }

    func issues(_ answer: BuildAnswer) -> [ValidationIssue] {
        var issues = [ValidationIssue]()
        if let link = appLinkUrl, !Self.validAppLink(link) {
            issues.append(ValidationIssue("invalid_app_link", "/interaction/appLinkUrl",
                                          "Invalid build link.",
                                          "Use an https:// or itms-beta:// URL."))
        }
        if answer.disposition == .approved {
            if !answer.observedBuild.utf8.elementsEqual(requiredBuild.utf8) {
                issues.append(ValidationIssue("build_mismatch", "/answer/observedBuild",
                                              "Wrong build.", "Use the required build."))
            }
            if !answer.checks.allSatisfy({ $0.result == .pass }) {
                issues.append(ValidationIssue("failed_check", "/answer/checks",
                                              "Failed check.", "Resolve failures."))
            }
        }
        let valid = answer.checks.map(\.id).validSubset(of: checks.map(\.id))
        if answer.checks.count != checks.count || !valid {
            issues.append(ContractCompatibility.invalidAnswer)
        }
        return issues
    }
}

extension DecisionRequest {
    func baselineIssue(for answer: AnswerPayload) -> ValidationIssue? {
        let mismatch = evidence.declaredItemCount.map { Int($0) != itemCount } ?? false
        if case let .choice(spec) = interaction, let manifest = spec.comparisonManifest {
            guard case let .choice(value) = answer, let id = value.selectedChoiceId,
                  spec.candidate(id)?.requiresFullCoverage == true else { return nil }
            let missing = manifest.pairs.contains {
                evidence.digest(for: $0.beforeAttachmentId) == nil
                    || evidence.digest(for: $0.afterAttachmentId) == nil
            }
            guard mismatch || missing else { return nil }
            return ValidationIssue("incomplete_baseline", "/interaction/comparisonManifest/pairs",
                                   "Incomplete baseline.", "Supply both images for each pair.")
        }
        guard mismatch else { return nil }
        return ValidationIssue("incomplete_baseline", "/evidence/declaredItemCount",
                               "Incomplete baseline.", "Supply every declared item.")
    }

    func evidenceIssues() -> [ValidationIssue] {
        var issues = [ValidationIssue]()
        func require(_ id: AttachmentId, _ digest: ContentDigest?, _ blind: Bool, _ path: String) {
            let attachment = evidence.attachments.first { $0.id == id }
            if blind, attachment?.blindSafe == false {
                issues.append(ValidationIssue("unsafe_blind_evidence", path, "Unsafe evidence.",
                                              "Use blind-safe evidence."))
            }
            guard case let .present(media) = attachment?.availability,
                  digest == nil || media.digest == digest
            else {
                issues.append(ValidationIssue("missing_evidence", path, "Missing evidence.",
                                              "Supply the matching media."))
                return
            }
        }
        var blind = false
        switch interaction {
        case let .choice(spec):
            issues += spec.evidenceIssues(evidence)
        case let .rank(spec):
            blind = spec.blind
            for (index, group) in spec.sets.enumerated() {
                for (offset, item) in group.variants.enumerated() {
                    let path = "/interaction/sets/\(index)/variants/\(offset)/attachmentId"
                    require(item.attachmentId, item.attachmentDigest, spec.blind, path)
                }
            }
        case let .rate(spec):
            blind = spec.blind
            for (index, item) in spec.items.enumerated() {
                let path = "/interaction/items/\(index)/attachmentId"
                require(item.attachmentId, item.attachmentDigest, spec.blind, path)
            }
        default: break
        }
        return issues + evidence.transcriptIssues(blind: blind)
    }

    var itemCount: Int {
        switch interaction {
        case let .choice(spec): spec.comparisonManifest?.pairs.count ?? spec.choices.count
        case let .permission(spec): Int(spec.quantity)
        case let .subset(spec): spec.items.count
        case let .rank(spec): spec.sets.count
        case let .rate(spec): spec.items.count
        case let .buildCheck(spec): spec.checks.count
        case .artifact, .response, .unknown: evidence.attachments.count
        }
    }
}
