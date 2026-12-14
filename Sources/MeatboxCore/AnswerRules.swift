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

extension ChoiceSpec {
    func accepts(_ answer: ChoiceAnswer) -> Bool {
        guard answer.scopes.validSubset(of: optionalScopes) else { return false }
        switch (answer.selectedChoiceId, answer.customResponse) {
        case let (id?, nil): return [id].validSubset(of: choices.map(\.id))
        case let (nil, text?): return allowCustomResponse && text.hasText
        default: return false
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
            switch row.preference {
            case .noPreference: return allowNoPreference
            case let .ordered(order):
                return order.variantIds.count == set.variants.count
                    && order.variantIds.validSubset(of: set.variants.map(\.id))
            }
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
    func issues(_ answer: BuildAnswer) -> [ValidationIssue] {
        var issues = [ValidationIssue]()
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
        switch interaction {
        case let .choice(spec):
            for (index, choice) in spec.choices.enumerated() {
                for (offset, key) in choice.attachmentIds.enumerated() {
                    let path = "/interaction/choices/\(index)/attachmentIds/\(offset)"
                    require(key, nil, false, path)
                }
            }
        case let .rank(spec):
            for (index, group) in spec.sets.enumerated() {
                for (offset, item) in group.variants.enumerated() {
                    let path = "/interaction/sets/\(index)/variants/\(offset)/attachmentId"
                    require(item.attachmentId, item.attachmentDigest, spec.blind, path)
                }
            }
        case let .rate(spec):
            for (index, item) in spec.items.enumerated() {
                let path = "/interaction/items/\(index)/attachmentId"
                require(item.attachmentId, item.attachmentDigest, spec.blind, path)
            }
        default: break
        }
        return issues
    }

    var itemCount: Int {
        switch interaction {
        case let .choice(spec): spec.choices.count
        case let .permission(spec): Int(spec.quantity)
        case let .subset(spec): spec.items.count
        case let .rank(spec): spec.sets.count
        case let .rate(spec): spec.items.count
        case let .buildCheck(spec): spec.checks.count
        case .artifact, .response, .unknown: evidence.attachments.count
        }
    }
}
