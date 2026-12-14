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
    }

    public let spec: ChoiceSpec
    public let evidence: Evidence
    public var manifest: ComparisonManifestEngine?
    public private(set) var viewedCandidateId: String?
    public private(set) var selectedChoiceId: String?
    public private(set) var pins: [AnchoredPin] = []
    public private(set) var candidateNotes: [CandidateNote] = []
    public private(set) var scopes: [String] = []
    public private(set) var editor: Editor?
    private var nextNumber: UInt32 = 1

    public init(spec: ChoiceSpec, evidence: Evidence) {
        self.spec = spec
        self.evidence = evidence
        manifest = spec.comparisonManifest.map {
            ComparisonManifestEngine(manifest: $0, evidence: evidence)
        }
        viewedCandidateId = spec.choices.first?.id
    }

    public mutating func revise(spec: ChoiceSpec, evidence: Evidence) {
        var revised = Self(spec: spec, evidence: evidence)
        revised.pins = pins
        revised.candidateNotes = candidateNotes
        revised.nextNumber = nextNumber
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

    public mutating func select(_ id: String) {
        guard canSelect(id) else { return }
        selectedChoiceId = id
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

    public var keyboardFocusRequested: Bool {
        editor != nil
    }

    public mutating func beginNoteEdit(for target: Editor) {
        switch target {
        case let .candidate(image):
            guard source(candidateId: image.candidateId, attachmentId: image.attachmentId) == image
            else { return }
        case let .pin(number):
            guard let pin = pins.first(where: { $0.number == number }), !isStale(pin)
            else { return }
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
        case nil: break
        }
    }

    public func answer() -> ChoiceAnswer? {
        guard let selectedChoiceId, canSelect(selectedChoiceId) else { return nil }
        let activePins = pins.filter { !isStale($0) }
        let notes = candidateNotes.filter { !isStale($0) }
        let flags = manifest?.flaggedPairIds ?? []
        let answer = ChoiceAnswer(selectedChoiceId: selectedChoiceId, customResponse: nil,
                                  scopes: scopes, pins: activePins.isEmpty ? nil : activePins,
                                  candidateNotes: notes.isEmpty ? nil : notes,
                                  flaggedPairIds: flags.isEmpty ? nil : flags)
        return spec.accepts(answer, evidence: evidence) ? answer : nil
    }
}
