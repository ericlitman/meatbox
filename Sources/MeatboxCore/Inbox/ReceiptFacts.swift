import Foundation

extension AnswerPayload {
    func lines(for original: DecisionRequest?) -> [String] {
        switch self {
        case let .response(value): [value.text] + (value.wrapUp ? ["Wrap up"] : [])
        case let .choice(value): value.lines(original)
        case let .permission(value): value.lines(original)
        case let .subset(value): value.lines(original)
        case let .rank(value): value.lines(original)
        case let .rate(value): value.lines(original)
        case let .buildCheck(value): value.lines(original)
        case .unknown: ["Update Meatbox to read this answer."]
        }
    }
}

private extension ChoiceAnswer {
    func lines(_ original: DecisionRequest?) -> [String] {
        let spec = if case let .choice(spec) = original?.interaction {
            spec
        } else {
            ChoiceSpec?.none
        }
        func label(_ id: String, _ digest: ContentDigest? = nil) -> String {
            guard let choice = spec?.candidate(id) else {
                return "Option unavailable"
            }
            if let digest, original?.evidence.attachments.contains(where: {
                guard choice.attachmentIds.contains($0.id),
                      case let .present(file) = $0.availability
                else { return false }
                return file.digest == digest
            }) != true {
                return "Previous image"
            }
            return choice.label
        }
        var lines = [customResponse ?? selectedChoiceId.map { label($0) } ?? "Option unavailable"]
        if let selectedChoiceId, selectedChoiceId.sameBytes(spec?.wrapUpChoiceId) {
            lines.append("Wrap up")
        }
        if let note {
            lines.append("Note · \(note)")
        }
        if !scopes.isEmpty {
            lines.append("Add-ons · \(scopes.joined(separator: ", "))")
        }
        for note in candidateNotes ?? [] {
            lines.append("\(label(note.candidateId, note.attachmentDigest)) · \(note.text)")
        }
        for pin in pins ?? [] {
            let name = label(pin.candidateId, pin.attachmentDigest)
            let horizontal = pin.point.horizontal.formatted(.percent.precision(.fractionLength(1)))
            let vertical = pin.point.vertical.formatted(.percent.precision(.fractionLength(1)))
            let time = pin.frameMs.map { "\($0.value) ms" }
            let parts = ["Pin \(pin.number)", name, "\(horizontal), \(vertical)", time, pin.note]
            lines.append(parts.compactMap(\.self).joined(separator: " · "))
        }
        for id in flaggedPairIds ?? [] {
            let pair = spec?.comparisonManifest?.pairs.first { $0.id.sameBytes(id) }
            lines.append("Flagged · \(pair?.name ?? id)")
        }
        return lines
    }
}

private extension MoneyAmount {
    var amountText: String {
        "\(currency.stringValue) \(amount.stringValue)"
    }
}

extension PermissionAnswer {
    func unconfirmedLines(_ original: DecisionRequest?) -> [String] {
        let attempt = switch decision {
        case .decline: "Decline not confirmed"
        case let .approve(grant): "Authorization not confirmed · \(grant.totalCap.amountText)"
        }
        return [attempt] + Self.terms(original, batch: true)
            + ["Confirmation uncertain. Refresh before trying again."]
    }

    fileprivate func lines(_ original: DecisionRequest?) -> [String] {
        switch decision {
        case .decline: ["Declined"] + Self.terms(original, batch: true)
        case let .approve(grant):
            ["Authorized once · \(grant.totalCap.amountText)",
             "Batch \(grant.batchId) · Revision \(grant.batchRevision)",
             "Expires \(grant.expiresAt.date.inboxTimestamp)"] + Self.terms(original, batch: false)
        }
    }

    private static func terms(_ original: DecisionRequest?, batch: Bool) -> [String] {
        guard case let .permission(spec) = original?.interaction else { return [] }
        var lines: [String] = []
        if batch {
            lines.append("Batch \(spec.batchId) · Revision \(spec.batchRevision)")
            if let expiry = original?.revision.expiresAt {
                lines.append("Expires \(expiry.date.inboxTimestamp)")
            }
        }
        lines += [spec.action, "Payer · \(spec.payer)", "Vendor · \(spec.vendor)",
                  "\(spec.quantity) \(spec.unit)", "Total cap · \(spec.totalCap.amountText)",
                  spec.feesIncluded ? "Fees included" : "Fees excluded",
                  "Maximum retries · \(spec.maxRetries)"]
        if let cap = spec.perItemCap {
            lines.append("Per item · \(cap.amountText)")
        }
        return lines
    }
}

private extension SubsetAnswer {
    func lines(_ original: DecisionRequest?) -> [String] {
        guard case let .subset(spec) = original?.interaction else { return ["Recheck only"] }
        func measurement(_ quantity: MeasuredQuantity) -> String {
            "\(quantity.value.stringValue) \(quantity.unit)"
        }
        let names = selectedItemIds.map { id in
            let item = spec.items.first { $0.id.sameBytes(id) }
            return item?.paths.joined(separator: ", ") ?? "Item unavailable"
        }
        return ["Recheck only"] + names + ["Measured \(spec.measurementTime.date.inboxTimestamp)",
                                           "Baseline · \(measurement(spec.baseline))",
                                           "Target · \(measurement(spec.target))",
                                           "Maximum gain · \(measurement(spec.maximumGain))"] +
            [spec.sharedBlocksNote].compactMap(\.self)
            + (spec.exclusions ?? []).map { "Excluded · \($0)" }
    }
}

private extension BuildAnswer {
    func lines(_ original: DecisionRequest?) -> [String] {
        let spec = if case let .buildCheck(value) = original?.interaction {
            value
        } else {
            BuildCheckSpec?.none
        }
        var lines = ["Observed build \(observedBuild)",
                     disposition == .needsChanges ? "Needs changes" : disposition.rawValue
                         .capitalized]
        if let spec {
            lines.insert("Required build \(spec.requiredBuild)", at: 0)
        }
        for check in checks {
            let label = spec?.checks.first { $0.id.sameBytes(check.id) }?.label ?? "Check"
            lines.append("\(label) · \(check.result.rawValue.capitalized)")
            if let note = check.note {
                lines.append(note)
            }
            lines += check.attachmentIds.map { "Screenshot · \($0.stringValue)" }
        }
        return lines
    }
}

public extension DecisionRequest {
    var receiptSamples: [(item: StudyItem, label: String)] {
        func labels(_ items: [StudyItem], set: Int? = nil) -> [(StudyItem, String)] {
            items.enumerated().map {
                ($1, BlindMetadataSanitizer.label(for: $1, blind: blinded, index: $0, set: set))
            }
        }
        switch interaction {
        case let .rank(spec): return spec.sets.enumerated().flatMap { labels(
                $1.variants,
                set: $0 + 1
            ) }
        case let .rate(spec): return labels(spec.items)
        default: return []
        }
    }
}

private extension MediaItemNote {
    func line(_ original: DecisionRequest?) -> String {
        let name = original?.receiptSamples.first {
            $0.item.id.sameBytes(itemId) && $0.item.attachmentDigest == attachmentDigest
        }?.label ?? "Sample"
        let time = playheadMs.map { " · \($0.value) ms" } ?? ""
        let location = point.map { " · \($0.horizontal), \($0.vertical)" } ?? ""
        return "\(name)\(time)\(location) · \(text)"
    }
}

private extension RankAnswer {
    func lines(_ original: DecisionRequest?) -> [String] {
        var lines: [String] = []
        let rankings: [Ranking]
        switch result {
        case let .complete(value): rankings = value.rankings
        case let .earlyStop(value):
            rankings = value.observations
            lines = ["Stopped early · Partial rankings", value.feedback]
        }
        for ranking in rankings {
            let sets = if case let .rank(spec) = original?.interaction {
                spec.sets
            } else {
                [RankSet]()
            }
            let index = sets.firstIndex { $0.id.sameBytes(ranking.setId) }
            let name = index.map { "Set \($0 + 1)" } ?? "Set unavailable"
            switch ranking.preference {
            case let .ordered(order):
                let labels = order.variantIds.map { id -> String in
                    let position = index.flatMap { index in
                        sets[index].variants.firstIndex { $0.id.sameBytes(id) }
                    }
                    guard let index, let position else { return "Sample unavailable" }
                    return BlindMetadataSanitizer.label(for: sets[index].variants[position],
                                                        blind: original?.blinded ?? true,
                                                        index: position, set: index + 1)
                }
                lines.append(name + " · " + labels.joined(separator: " → "))
            case .noPreference: lines.append("\(name) · No preference")
            case let .broken(value): lines.append("\(name) · Broken · \(value.reason)")
            }
        }
        return lines + (itemNotes ?? []).map { $0.line(original) }
    }
}

private extension RateAnswer {
    func lines(_ original: DecisionRequest?) -> [String] {
        var lines: [String] = []
        let ratings: [Rating]
        switch result {
        case let .complete(value): ratings = value.ratings
        case let .earlyStop(value):
            ratings = value.observations
            lines = ["Stopped early · Partial ratings", value.feedback]
        }
        let samples = original?.receiptSamples ?? []
        for rating in ratings {
            let label = samples.first { $0.item.id.sameBytes(rating.itemId) }?.label
                ?? "Sample unavailable"
            switch rating.evaluation {
            case let .rated(score):
                let scale = if case let .rate(spec) = original?.interaction {
                    spec.scale
                } else {
                    [ScaleValue]()
                }
                let value = scale.first { $0.id.sameBytes(score.valueId) }?.label
                    ?? "Score unavailable"
                lines.append("\(label) · \(value)")
            case .skippedNegative: lines.append("\(label) · Skipped · Negative")
            case let .broken(value): lines.append("\(label) · Broken · \(value.reason)")
            }
        }
        return lines + (itemNotes ?? []).map { $0.line(original) }
    }
}

public extension Attachment {
    var contentKey: String {
        switch availability {
        case let .present(content): "\(id.stringValue):\(content.digest.stringValue)"
        case .missing: "\(id.stringValue):missing"
        }
    }
}
