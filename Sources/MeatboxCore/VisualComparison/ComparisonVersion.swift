import Foundation

public struct ComparisonVersion: Equatable, Sendable {
    public struct AnsweredMark: Equatable, Sendable {
        public let number: UInt32
        public let note: String
        public let answer: String?
    }

    public struct Exchange: Equatable, Sendable {
        public let marks: [AnsweredMark]
        public let reply: String?
    }

    public let number: Int
    public let revision: UInt32
    public let marks: [ImageMark]
    public let exchanges: [Exchange]
    private let afters: [Data: Attachment]

    public var label: String {
        "After \(number)"
    }

    public func after(for pair: ComparisonPair) -> Attachment? {
        afters[Data(pair.id.utf8)]
    }

    fileprivate init(
        number: Int, run: [DecisionRequest], previous: DecisionRequest?, current: DecisionRequest
    ) {
        let last = run.last ?? current
        let revisions = (run.first ?? last).revision.revision ... last.revision.revision
        let before = previous?.clarifications ?? []
        let answeredHere = last.clarifications.indices.filter { index in
            last.clarifications[index].reply != nil
                && !(before.indices.contains(index) && before[index].reply != nil)
        }
        self.number = number
        revision = last.revision.revision
        marks = current.clarifications.map(\.question)
            .filter { revisions.contains($0.baseRevision) }.flatMap(\.marks)
        exchanges = current.clarifications.enumerated().compactMap { index, item in
            guard let reply = item.reply, !item.question.marks.isEmpty,
                  answeredHere.contains(index) || revisions.contains(item.question.baseRevision)
            else { return nil }
            return Exchange(marks: item.question.marks.map { mark in
                AnsweredMark(number: mark.number, note: mark.note,
                             answer: reply.markAnswers.first { $0.number == mark.number }?.text)
            }, reply: current.visibleReplyText(reply))
        }
        let pairs = current.comparisonPairs
        afters = Dictionary(pairs.compactMap { pair in
            last.versionedAfter(for: pair, among: pairs).map { (Data(pair.id.utf8), $0) }
        }, uniquingKeysWith: { first, _ in first })
    }
}

public extension DecisionRequest {
    func versions(from history: [DecisionRequest]) -> [ComparisonVersion] {
        guard !comparisonPairs.isEmpty else { return [] }
        let earlier = history.filter {
            hasPublished($0) && $0.revision.revision < revision.revision
                && !$0.comparisonPairs.isEmpty
        }.sorted { $0.revision.revision < $1.revision.revision }
        var runs: [[DecisionRequest]] = []
        for stored in earlier + [self] {
            if let last = runs.last?.last, last.afterDigests == stored.afterDigests {
                runs[runs.count - 1].append(stored)
            } else {
                runs.append([stored])
            }
        }
        return runs.indices.map { index in
            ComparisonVersion(number: index + 1, run: runs[index],
                              previous: index == 0 ? nil : runs[index - 1].last, current: self)
        }
    }

    var clarificationsOutsideVersions: [Clarification] {
        comparisonPairs.isEmpty ? clarifications :
            clarifications.filter { $0.question.marks.isEmpty || $0.reply == nil }
    }

    func awaitsReply(to clarification: Clarification) -> Bool {
        revision.state == .waitingForReply
            && clarifications.last { $0.reply == nil } == clarification
    }
}

private extension DecisionRequest {
    var comparisonPairs: [ComparisonPair] {
        guard case let .choice(spec) = interaction else { return [] }
        return spec.comparisonManifest?.pairs ?? []
    }

    var afterDigests: [String] {
        comparisonPairs.compactMap(\.afterAttachmentId)
            .compactMap { evidence.digest(for: $0)?.stringValue }.sorted()
    }

    func versionedAfter(
        for pair: ComparisonPair, among current: [ComparisonPair]
    ) -> Attachment? {
        let sole = comparisonPairs.count == 1 && current.count == 1 ? comparisonPairs.first : nil
        guard let match = comparisonPairs.first(where: { $0.id.sameBytes(pair.id) }) ?? sole,
              var image = evidence.attachments.first(where: { $0.id == match.afterAttachmentId }),
              let versioned = try? AttachmentId("\(image.id.stringValue)@\(revision.revision)")
        else { return nil }
        image.id = versioned
        return image
    }
}
