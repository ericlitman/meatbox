import Foundation

public extension String {
    func sameBytes(_ other: String?) -> Bool {
        other.map { utf8.elementsEqual($0.utf8) } ?? false
    }
}

public extension AnswerPayload {
    func canonicalBytes() throws -> Data {
        try Self.encoder.encode(normalized())
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    private func normalized() throws -> Self {
        switch self {
        case let .choice(value):
            try .choice(ChoiceAnswer(selectedChoiceId: value.selectedChoiceId,
                                     customResponse: value.customResponse,
                                     note: value.note,
                                     scopes: value.scopes.unordered(),
                                     pins: (value.pins ?? []).unordered(),
                                     candidateNotes: (value.candidateNotes ?? []).unordered(),
                                     flaggedPairIds: (value.flaggedPairIds ?? []).unordered(),
                                     attachments: value.attachments?.nonEmpty))
        case let .subset(value):
            try .subset(SubsetAnswer(selectedItemIds: value.selectedItemIds.unordered(),
                                     permittedAction: value.permittedAction))
        case let .rank(value):
            try .rank(RankAnswer(result: value.result.normalized(),
                                 itemNotes: (value.itemNotes ?? []).unordered()))
        case let .rate(value):
            try .rate(RateAnswer(result: value.result.normalized(),
                                 itemNotes: (value.itemNotes ?? []).unordered()))
        case let .buildCheck(value):
            try .buildCheck(BuildAnswer(observedBuild: value.observedBuild,
                                        checks: value.checks.map(\.normalized).unordered(),
                                        disposition: value.disposition))
        case let .response(value):
            .response(ResponseAnswer(text: value.text, wrapUp: value.wrapUp,
                                     attachments: value.attachments?.nonEmpty))
        case .permission, .unknown: self
        }
    }

    fileprivate static func bytes(_ value: some Encodable) throws -> Data {
        try encoder.encode(value)
    }
}

private extension CheckResult {
    var normalized: Self {
        CheckResult(id: id, result: result, note: note?.hasText == true ? note : nil,
                    attachmentIds: attachmentIds)
    }
}

private extension RankingResult {
    func normalized() throws -> Self {
        switch self {
        case let .complete(value): try .complete(Rankings(rankings: value.rankings.unordered()))
        case let .earlyStop(value):
            try .earlyStop(PartialRankings(feedback: value.feedback,
                                           observations: value.observations.unordered()))
        }
    }
}

private extension RatingResult {
    func normalized() throws -> Self {
        switch self {
        case let .complete(value): try .complete(Ratings(ratings: value.ratings.unordered()))
        case let .earlyStop(value):
            try .earlyStop(PartialRatings(feedback: value.feedback,
                                          observations: value.observations.unordered()))
        }
    }
}

private extension Array {
    var nonEmpty: Self? {
        isEmpty ? nil : self
    }
}

private extension Array where Element: Encodable {
    func unordered() throws -> Self {
        try map { try (AnswerPayload.bytes($0), $0) }
            .sorted { $0.0.lexicographicallyPrecedes($1.0) }
            .map(\.1)
    }
}
