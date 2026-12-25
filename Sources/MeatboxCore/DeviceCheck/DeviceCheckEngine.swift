import CryptoKit
import Foundation

public struct BuildBlocker: Error, Equatable, Sendable {
    public let message: String
}

public struct DeviceCheckEngine: Equatable, Sendable {
    public struct Observation: Equatable, Sendable {
        public fileprivate(set) var status = CheckStatus.untouched
        public fileprivate(set) var note = ""
        public fileprivate(set) var screenshot: PresentMedia?
        public fileprivate(set) var attachmentId: AttachmentId?
        fileprivate(set) var carriedAttachmentIds: [AttachmentId] = []
    }

    struct CheckEntry: Codable, Equatable {
        var build: String
        var status = CheckStatus.untouched
        var screenshot: PresentMedia?
        var attachmentId: AttachmentId?
        var carriedAttachmentIds: [AttachmentId]?
    }

    public let spec: BuildCheckSpec
    public private(set) var document: DraftDocument

    public init(spec: BuildCheckSpec, document: DraftDocument) {
        self.spec = spec
        self.document = document
        canonicalizeBuilds()
    }

    private mutating func canonicalizeBuilds() {
        let selected = document.selectedChoiceId
        for item in document.items {
            guard var entry = document.payload(CheckEntry.self, item: item.itemId,
                                               digest: item.attachmentDigest),
                item.attachmentDigest == Self.digest(entry.build) else { continue }
            let (raw, build) = (entry.build, canonical(entry.build))
            guard !build.isEmpty, !build.sameBytes(raw) else { continue }
            let wins = raw.sameBytes(selected)
                || result(for: item.itemId, build: build) == Observation()
            if wins, result(for: item.itemId, build: raw) != Observation() {
                entry.build = build
                document.edit(item.itemId, digest: Self.digest(build)) { fields in
                    fields.note = item.note
                    fields.encode(entry)
                }
            }
            document.items.removeAll {
                $0.itemId.sameBytes(item.itemId) && $0.attachmentDigest == item.attachmentDigest
            }
        }
        let build = selected.map(canonical)
        document.selectedChoiceId = build?.isEmpty == true ? nil : build
    }

    public var observedBuild: String {
        document.selectedChoiceId ?? spec.requiredBuild
    }

    public var observesRequiredBuild: Bool {
        observedBuild.utf8.elementsEqual(spec.requiredBuild.utf8)
    }

    public mutating func observe(_ build: String) {
        let build = canonical(build)
        guard !build.isEmpty else { return }
        document.selectedChoiceId = build
    }

    public func hasRecordedResults(for build: String) -> Bool {
        spec.checks.contains { result(for: $0.id, build: build) != Observation() }
    }

    public mutating func correct(_ old: String, to new: String) {
        let (source, target) = (canonical(old), canonical(new))
        guard !target.isEmpty else { return }
        if !source.sameBytes(target), !hasRecordedResults(for: target) {
            for check in spec.checks {
                let recorded = result(for: check.id, build: source)
                guard recorded != Observation() else { continue }
                edit(check.id, build: target) { entry, note in
                    entry.status = recorded.status
                    entry.screenshot = recorded.screenshot
                    entry.attachmentId = recorded.attachmentId
                    entry.carriedAttachmentIds = recorded.carriedAttachmentIds
                    note = recorded.note.isEmpty ? nil : recorded.note
                }
                document.items.removeAll {
                    $0.itemId.utf8.elementsEqual(check.id.utf8)
                        && $0.attachmentDigest == Self.digest(source)
                }
            }
        }
        document.selectedChoiceId = target
    }

    public func canonical(_ build: String) -> String {
        let trimmed = build.trimmingWhitespace
        return trimmed.utf8.elementsEqual(spec.requiredBuild.trimmingWhitespace.utf8)
            ? spec.requiredBuild : trimmed
    }

    public func result(for id: String) -> Observation {
        result(for: id, build: observedBuild)
    }

    public func result(for id: String, build: String) -> Observation {
        let key = Self.digest(build)
        guard let entry = document.payload(CheckEntry.self, item: id, digest: key),
              entry.build.utf8.elementsEqual(build.utf8) else { return Observation() }
        return Observation(status: entry.status, note: document.item(id, digest: key)?.note ?? "",
                           screenshot: entry.screenshot, attachmentId: entry.attachmentId,
                           carriedAttachmentIds: entry.carriedAttachmentIds ?? [])
    }

    public var previousLater: [String] {
        let ids = spec.checks.map(\.id)
        var builds = Set(document.items.compactMap { item -> String? in
            guard ids.contains(where: { $0.utf8.elementsEqual(item.itemId.utf8) }),
                  let entry = document.payload(CheckEntry.self, item: item.itemId,
                                               digest: item.attachmentDigest),
                  item.attachmentDigest == Self.digest(entry.build), entry.status == .later,
                  !entry.build.utf8.elementsEqual(spec.requiredBuild.utf8) else { return nil }
            return entry.build
        })
        if let previous = spec.previousLaterFromBuild {
            builds.insert(previous)
        }
        return builds.sorted()
    }

    static func digest(_ build: String) -> ContentDigest {
        ContentDigest(hashing: "meatbox.build.v1\n" + build)
    }

    private mutating func edit(
        _ id: String,
        build: String,
        change: (inout CheckEntry, inout String?) -> Void
    ) {
        guard build.hasText, spec.checks.contains(where: { $0.id == id }) else { return }
        let build = canonical(build)
        let key = Self.digest(build)
        var entry = document.payload(CheckEntry.self, item: id, digest: key)
            ?? CheckEntry(build: build)
        document.edit(id, digest: key) { fields in
            change(&entry, &fields.note)
            fields.encode(entry)
        }
        document.selectedChoiceId = document.selectedChoiceId ?? build
    }

    public mutating func mark(_ id: String, _ status: CheckStatus, on build: String) {
        edit(id, build: build) { entry, _ in entry.status = status }
    }

    public mutating func note(_ text: String, for id: String, on build: String) {
        edit(id, build: build) { _, note in note = text.isEmpty ? nil : text }
    }

    public mutating func screenshot(_ media: PresentMedia?, for id: String, on build: String) {
        edit(id, build: build) { entry, _ in
            entry.screenshot = media
            entry.attachmentId = nil
            entry.carriedAttachmentIds = nil
        }
    }

    public mutating func removeScreenshot(
        _ digest: ContentDigest,
        for id: String,
        on build: String
    ) {
        let build = canonical(build)
        guard result(for: id, build: build).screenshot?.digest == digest else { return }
        screenshot(nil, for: id, on: build)
    }

    public mutating func uploaded(
        _ attachment: AttachmentId,
        digest: ContentDigest,
        build: String,
        check: String
    ) {
        let build = canonical(build)
        let builds = result(for: check, build: build).screenshot?.digest == digest
            ? [build] : buildsAwaitingUpload(of: digest, for: check)
        for build in builds {
            edit(check, build: build) { entry, _ in entry.attachmentId = attachment }
        }
    }

    private func buildsAwaitingUpload(of digest: ContentDigest, for check: String) -> [String] {
        document.items.compactMap { item in
            guard item.itemId.utf8.elementsEqual(check.utf8),
                  let entry = document.payload(CheckEntry.self, item: check,
                                               digest: item.attachmentDigest),
                  entry.screenshot?.digest == digest, entry.attachmentId == nil
            else { return nil }
            return entry.build
        }
    }

    public func answer(_ disposition: Disposition) -> BuildAnswer? {
        guard case let .success(answer) = draftAnswer(disposition),
              spec.issues(answer).isEmpty else { return nil }
        return answer
    }

    public func submission(
        _ disposition: Disposition, for request: DecisionRequest, correcting: Bool
    ) -> Result<AnswerPayload, BuildBlocker> {
        draftAnswer(disposition).flatMap { answer in
            let payload = AnswerPayload.buildCheck(answer)
            let issue = InboxActionController.issues(for: payload, request: request,
                                                     correcting: correcting).first
            return issue.map { .failure(BuildBlocker(message: $0.message)) } ?? .success(payload)
        }
    }

    public func hint(
        for request: DecisionRequest, correcting: Bool, disposition: Disposition?
    ) -> String? {
        guard let disposition = correcting ? disposition : .approved else {
            return "Choose a disposition"
        }
        guard case let .failure(blocker) = submission(disposition, for: request,
                                                      correcting: correcting) else { return nil }
        return blocker.message
    }

    private func draftAnswer(_ disposition: Disposition) -> Result<BuildAnswer, BuildBlocker> {
        let results = spec.checks.map { (id: $0.id, observation: result(for: $0.id)) }
        if let message = blocker(disposition, results.map(\.observation)) {
            return .failure(BuildBlocker(message: message))
        }
        return .success(BuildAnswer(
            observedBuild: observedBuild,
            checks: results.map { id, observation in
                CheckResult(id: id, result: observation.status,
                            note: observation.note.hasText ? observation.note : nil,
                            attachmentIds: [observation.attachmentId].compactMap(\.self)
                                + observation.carriedAttachmentIds)
            },
            disposition: disposition
        ))
    }

    private func blocker(_ disposition: Disposition, _ results: [Observation]) -> String? {
        guard observedBuild.hasText else { return "Enter observed build" }
        if results.contains(where: { $0.screenshot != nil && $0.attachmentId == nil }) {
            return "Finish screenshot uploads"
        }
        if disposition == .approved {
            guard observesRequiredBuild else { return "Testing a different build" }
            let failed = results.count { $0.status == .fail }
            if failed > 0 {
                return failed == 1 ? "1 check failed" : "\(failed) checks failed"
            }
            let remaining = results.count { $0.status != .pass }
            if remaining > 0 {
                return remaining == 1 ? "1 check left to pass" : "\(remaining) checks left to pass"
            }
        }
        return results.isEmpty ? ContractCompatibility.invalidAnswer.message : nil
    }
}

private extension String {
    var trimmingWhitespace: String {
        let scalars = unicodeScalars.drop { $0.properties.isWhitespace }
        let end = scalars.lastIndex { !$0.properties.isWhitespace }
        return end.map { String(scalars[...$0]) } ?? ""
    }
}

public extension DraftDocument {
    var observedBuild: String {
        get { selectedChoiceId ?? "" }
        set { selectedChoiceId = newValue.isEmpty ? nil : newValue }
    }
}

public extension DraftFileStore {
    func saveScreenshot(_ bytes: Data) throws -> PresentMedia {
        let digest = try ContentDigest("sha256:" + SHA256.hash(data: bytes).hex)
        try account.access {
            let folder = account.directory.appending(path: "screenshots")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(component: String(digest.stringValue.suffix(64)))
            try bytes.write(to: file, options: .atomic)
        }
        return PresentMedia(digest: digest, byteSize: MediaCount(milliseconds: Int64(bytes.count)))
    }

    func screenshot(_ digest: ContentDigest) throws -> Data {
        try account.access {
            let file = account.directory.appending(path: "screenshots")
                .appending(component: String(digest.stringValue.suffix(64)))
            let bytes = try Data(contentsOf: file)
            guard "sha256:" + SHA256.hash(data: bytes).hex == digest.stringValue
            else { throw InboxError.invalidMedia }
            return bytes
        }
    }
}

public extension BuildCheckSpec {
    var testFlightLink: URL? {
        guard let link = appLinkUrl, Self.validAppLink(link) else { return nil }
        return URL(string: link, encodingInvalidCharacters: false)
    }
}
