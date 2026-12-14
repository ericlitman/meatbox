import CryptoKit
import Foundation

public struct DeviceCheckEngine: Equatable, Sendable {
    public struct Observation: Equatable, Sendable {
        public fileprivate(set) var status = CheckStatus.untouched
        public fileprivate(set) var note = ""
        public fileprivate(set) var screenshot: PresentMedia?
        public fileprivate(set) var attachmentId: AttachmentId?
        fileprivate(set) var carriedAttachmentIds: [AttachmentId] = []
    }

    struct CheckEntry: Codable, Equatable {
        let build: String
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
    }

    public var observedBuild: String {
        document.observedBuild
    }

    public mutating func observe(_ build: String) {
        document.observedBuild = build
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
        let key = Self.digest(build)
        var entry = document.payload(CheckEntry.self, item: id, digest: key)
            ?? CheckEntry(build: build)
        document.edit(id, digest: key) { fields in
            change(&entry, &fields.note)
            fields.encode(entry)
        }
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
        guard result(for: id, build: build).screenshot?.digest == digest else { return }
        screenshot(nil, for: id, on: build)
    }

    public mutating func uploaded(
        _ attachment: AttachmentId,
        digest: ContentDigest,
        build: String,
        check: String
    ) {
        guard result(for: check, build: build).screenshot?.digest == digest else { return }
        edit(check, build: build) { entry, _ in entry.attachmentId = attachment }
    }

    public func answer(_ disposition: Disposition) -> BuildAnswer? {
        guard observedBuild.hasText, !spec.checks.isEmpty else { return nil }
        var checks: [CheckResult] = []
        for check in spec.checks {
            let observation = result(for: check.id)
            if observation.screenshot != nil, observation.attachmentId == nil {
                return nil
            }
            let ids = [observation.attachmentId].compactMap(\.self)
                + observation.carriedAttachmentIds
            checks.append(CheckResult(id: check.id, result: observation.status,
                                      note: observation.note.hasText ? observation.note : nil,
                                      attachmentIds: ids))
        }
        let answer = BuildAnswer(observedBuild: observedBuild, checks: checks,
                                 disposition: disposition)
        return spec.issues(answer).isEmpty ? answer : nil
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
