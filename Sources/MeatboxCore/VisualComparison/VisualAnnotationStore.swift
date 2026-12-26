import Foundation

public struct VisualSource: Hashable, Sendable {
    public let candidateId: String
    public let attachmentId: AttachmentId
    public let digest: ContentDigest

    func matches(_ pin: AnchoredPin) -> Bool {
        candidateId.utf8.elementsEqual(pin.candidateId.utf8)
            && attachmentId == pin.attachmentId && digest == pin.attachmentDigest
    }

    func matches(_ note: CandidateNote) -> Bool {
        candidateId.utf8.elementsEqual(note.candidateId.utf8) && digest == note.attachmentDigest
    }
}

public struct VisualAnnotationStore: Sendable {
    public enum Editor: Hashable, Sendable {
        case candidate(VisualSource)
        case pin(UInt32)
        case mark(UInt32)
    }

    public let spec: ChoiceSpec
    public let evidence: Evidence
    public var manifest: ComparisonManifestEngine?
    public private(set) var viewedCandidateId: String?
    public private(set) var selectedChoiceId: String?
    public private(set) var pins: [AnchoredPin] = []
    public private(set) var candidateNotes: [CandidateNote] = []
    public private(set) var marks: [ImageMark] = []
    public private(set) var scopes: [String] = []
    public private(set) var editor: Editor?
    private var nextNumber: UInt32 = 1
    private let accountId: AccountId
    private let requestId: RequestId
    private let revision: UInt32

    public init?(request: DecisionRequest) {
        guard case let .choice(spec) = request.interaction else { return nil }
        self.spec = spec
        evidence = request.evidence
        accountId = request.authority.recipientId
        requestId = request.identity.requestId
        revision = request.revision.revision
        manifest = spec.comparisonManifest.map {
            ComparisonManifestEngine(manifest: $0, evidence: request.evidence)
        }
        viewedCandidateId = spec.orderedChoices.first?.id
    }

    public func reviews(_ request: DecisionRequest) -> Bool {
        guard case let .choice(spec) = request.interaction else { return false }
        return drafts(for: request) && revision == request.revision.revision && self.spec == spec
            && evidence == request.evidence
    }

    public func accepts(_ request: DecisionRequest, at now: Date) -> Bool {
        request.revision.state == .open && reviews(request)
            && ContractCompatibility.checkWriteSupport(request).isEmpty
            && request.revision.expiresAt.map { now < $0.date } != false
    }

    private func drafts(for request: DecisionRequest) -> Bool {
        accountId == request.authority.recipientId && requestId == request.identity.requestId
    }

    public mutating func revise(_ request: DecisionRequest) {
        guard var revised = Self(request: request) else { return }
        if drafts(for: request) {
            revised.pins = pins
            revised.candidateNotes = candidateNotes
            revised.nextNumber = nextNumber
        }
        self = revised
    }

    public func source(candidateId: String, attachmentId: AttachmentId) -> VisualSource? {
        guard spec.candidate(candidateId)?.attachmentIds.contains(attachmentId) == true,
              let digest = evidence.digest(for: attachmentId) else { return nil }
        return VisualSource(candidateId: candidateId, attachmentId: attachmentId, digest: digest)
    }

    public func isStale(_ pin: AnchoredPin) -> Bool {
        source(candidateId: pin.candidateId, attachmentId: pin.attachmentId)?.digest
            != pin.attachmentDigest
    }

    public func isStale(_ note: CandidateNote) -> Bool {
        spec.candidate(note.candidateId)?.attachmentIds.contains {
            evidence.digest(for: $0) == note.attachmentDigest
        } != true
    }

    public func pins(for source: VisualSource) -> [AnchoredPin] {
        pins.filter { source.matches($0) }
    }

    public mutating func inspect(_ id: String) {
        guard spec.candidate(id) != nil else { return }
        endNoteEdit()
        viewedCandidateId = id
    }

    public func canSelect(_ id: String) -> Bool {
        guard let choice = spec.candidate(id) else { return false }
        let count = evidence.declaredItemCount.map(Int.init)
        if manifest == nil, let count, count != spec.choices.count {
            return false
        }
        return choice.requiresFullCoverage != true || manifest?.coverageStatus == .complete
    }

    public var selectedChoice: Choice? {
        selectedChoiceId.flatMap(spec.candidate)
    }

    public func isSelected(_ id: String) -> Bool {
        selectedChoiceId?.utf8.elementsEqual(id.utf8) == true
    }

    public mutating func select(_ id: String?) {
        if let id, !canSelect(id) {
            return
        }
        selectedChoiceId = id
    }

    public func includesScope(_ scope: String) -> Bool {
        scopes.contains { $0.utf8.elementsEqual(scope.utf8) }
    }

    public mutating func setScope(_ scope: String, enabled: Bool) {
        guard [scope].validSubset(of: spec.optionalScopes) else { return }
        scopes.removeAll { $0.utf8.elementsEqual(scope.utf8) }
        if enabled {
            scopes.append(scope)
        }
    }

    public mutating func placePin(on image: VisualSource, at point: NormalizedPoint) {
        endNoteEdit()
        guard source(candidateId: image.candidateId, attachmentId: image.attachmentId) == image,
              nextNumber < UInt32.max else { return }
        pins.append(AnchoredPin(number: nextNumber, candidateId: image.candidateId,
                                attachmentId: image.attachmentId, attachmentDigest: image.digest,
                                point: point, frameMs: nil, note: nil))
        nextNumber += 1
    }

    public mutating func movePin(_ number: UInt32, to point: NormalizedPoint) {
        endNoteEdit()
        guard let pin = pins.first(where: { $0.number == number }) else { return }
        update(pin, point: point, note: pin.note)
    }

    public mutating func removePin(_ number: UInt32) {
        endNoteEdit()
        pins.removeAll { $0.number == number }
    }

    private mutating func update(_ pin: AnchoredPin, point: NormalizedPoint, note: String?) {
        guard !isStale(pin), let index = pins.firstIndex(of: pin) else { return }
        pins[index] = AnchoredPin(number: pin.number, candidateId: pin.candidateId,
                                  attachmentId: pin.attachmentId,
                                  attachmentDigest: pin.attachmentDigest, point: point,
                                  frameMs: pin.frameMs, note: note)
    }

    public mutating func beginNoteEdit(for target: Editor) {
        switch target {
        case let .candidate(image):
            guard source(candidateId: image.candidateId, attachmentId: image.attachmentId) == image
            else { return }
        case let .pin(number):
            guard let pin = pins.first(where: { $0.number == number }), !isStale(pin)
            else { return }
        case let .mark(number):
            guard marks.contains(where: { $0.number == number }) else { return }
        }
        editor = target
    }

    public mutating func endNoteEdit() {
        editor = nil
    }

    public func text(for target: Editor) -> String {
        switch target {
        case let .candidate(image): candidateNotes.first { image.matches($0) }?.text ?? ""
        case let .pin(number): pins.first { $0.number == number }?.note ?? ""
        case let .mark(number): marks.first { $0.number == number }?.note ?? ""
        }
    }

    public mutating func setNote(_ text: String) {
        switch editor {
        case let .candidate(image):
            candidateNotes.removeAll { image.matches($0) }
            if text.hasText {
                candidateNotes.append(CandidateNote(candidateId: image.candidateId,
                                                    attachmentDigest: image.digest, text: text))
            }
        case let .pin(number):
            guard let pin = pins.first(where: { $0.number == number }) else { return }
            update(pin, point: pin.point, note: text.hasText ? text : nil)
        case let .mark(number):
            guard let index = marks.firstIndex(where: { $0.number == number }) else { return }
            marks[index].note = text
        case nil: break
        }
    }

    public mutating func removeCandidateNote(for image: VisualSource) {
        candidateNotes.removeAll { image.matches($0) }
    }

    public func answer(
        replyText: String? = nil, attachments: [ReplyAttachment] = []
    ) -> ChoiceAnswer? {
        if let selectedChoiceId, !canSelect(selectedChoiceId) {
            return nil
        }
        let activePins = pins.filter { !isStale($0) }
        let notes = candidateNotes.filter { !isStale($0) }
        let flags = manifest?.flaggedPairIds ?? []
        let answer = ChoiceAnswer(selectedChoiceId: selectedChoiceId, replyText: replyText,
                                  scopes: scopes, pins: activePins,
                                  candidateNotes: notes,
                                  flaggedPairIds: flags, attachments: attachments)
        return spec.accepts(answer, evidence: evidence) ? answer : nil
    }
}

public extension VisualAnnotationStore {
    func markTarget(for id: AttachmentId) -> (id: AttachmentId, digest: ContentDigest)? {
        let paired = spec.comparisonManifest?.pairs.contains { $0.shows(id) } == true
        guard paired, let image = evidence.attachments.first(where: { $0.id == id }),
              image.mediaType.hasPrefix("image/"), let digest = evidence.digest(for: id)
        else { return nil }
        return (id, digest)
    }

    func marks(for id: AttachmentId, digest: ContentDigest) -> [ImageMark] {
        marks.filter { $0.attachmentId == id && $0.attachmentDigest == digest }
    }

    @discardableResult
    mutating func placeMark(on id: AttachmentId, area: ImageMark.Area) -> UInt32? {
        let last = marks.map(\.number).max() ?? 0
        guard let target = markTarget(for: id), last < .max else { return nil }
        marks.append(ImageMark(number: last + 1, attachmentId: target.id,
                               attachmentDigest: target.digest, area: area, note: ""))
        return last + 1
    }

    mutating func moveMark(_ number: UInt32, to area: ImageMark.Area) {
        guard let index = marks.firstIndex(where: { $0.number == number }) else { return }
        marks[index].area = area
    }

    mutating func removeMark(_ number: UInt32) {
        if editor == .mark(number) {
            endNoteEdit()
        }
        marks.removeAll { $0.number == number }
    }
}

public extension ComparisonPair {
    func shows(_ id: AttachmentId) -> Bool {
        beforeAttachmentId == id || afterAttachmentId == id
    }
}

public extension ImageMark.Area {
    var anchor: NormalizedPoint {
        switch self {
        case let .point(point): point
        case let .box(box): NormalizedPoint(clampingX: box.horizontal, y: box.vertical)
        }
    }

    func moved(x deltaX: Double, y deltaY: Double) -> Self {
        func clamped(_ start: Double, _ delta: Double, _ length: Double) -> Double {
            min(1 - length, max(0, start + delta))
        }
        switch self {
        case let .point(point):
            return .point(NormalizedPoint(clampingX: point.horizontal + deltaX,
                                          y: point.vertical + deltaY))
        case let .box(box):
            let moved = try? NormalizedBox(x: clamped(box.horizontal, deltaX, box.width),
                                           y: clamped(box.vertical, deltaY, box.height),
                                           width: box.width, height: box.height)
            return .box(moved ?? box)
        }
    }
}

public extension DecisionRequest {
    var reviewsVisually: Bool {
        guard case let .choice(spec) = interaction else { return false }
        let images = evidence.attachments.filter { $0.mediaType.hasPrefix("image/") }.map(\.id)
        return spec.comparisonManifest != nil
            || spec.choices.contains { $0.attachmentIds.contains(where: images.contains) }
    }
}

public struct VisualDraft: Codable, Equatable, Sendable {
    public let selectedChoiceId: String?
    let customResponse: String
    let scopes: [String]
    let pins: [AnchoredPin]
    let candidateNotes: [CandidateNote]
    let flaggedPairIds: [String]
    @OmitEmpty var marks: [ImageMark] = []
}

public extension VisualAnnotationStore {
    var draft: VisualDraft {
        VisualDraft(selectedChoiceId: selectedChoiceId, customResponse: "",
                    scopes: scopes, pins: pins, candidateNotes: candidateNotes,
                    flaggedPairIds: manifest?.flaggedPairIds ?? [], marks: marks)
    }

    mutating func restore(_ draft: VisualDraft) {
        endNoteEdit()
        selectedChoiceId = nil
        scopes = []
        if let id = draft.selectedChoiceId {
            select(id)
        }
        for scope in draft.scopes {
            setScope(scope, enabled: true)
        }
        pins = draft.pins
        candidateNotes = draft.candidateNotes
        marks = draft.marks
        nextNumber = pins.map(\.number).max().map { $0 < .max ? $0 + 1 : $0 } ?? 1
        for id in manifest?.flaggedPairIds ?? [] {
            manifest?.toggleFlag(id)
        }
        for id in draft.flaggedPairIds where manifest?.isFlagged(id) == false {
            manifest?.toggleFlag(id)
        }
    }
}
