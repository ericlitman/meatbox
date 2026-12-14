import CryptoKit
import Foundation

public struct DeviceCheckEngine: Equatable, Sendable {
    public struct Observation: Codable, Equatable, Sendable {
        public fileprivate(set) var status = CheckStatus.untouched
        public fileprivate(set) var note = ""
        public fileprivate(set) var screenshot: ContentDigest?
        public fileprivate(set) var attachmentId: AttachmentId?
    }

    public struct Progress: Codable, Equatable, Sendable {
        public fileprivate(set) var resultsByBuild: [String: [String: Observation]] = [:]
        fileprivate var observedBuild = ""
        fileprivate var requiredBuild = ""
    }

    public let spec: BuildCheckSpec
    public var progress: Progress
    public var observedBuild: String {
        progress.observedBuild
    }

    public var resultsByBuild: [String: [String: Observation]] {
        progress.resultsByBuild
    }

    public init(spec: BuildCheckSpec, draft: DraftDocument? = nil) throws {
        self.spec = spec
        progress = try draft?.review(Progress.self) ?? Progress()
        if !progress.requiredBuild.utf8.elementsEqual(spec.requiredBuild.utf8) {
            progress.requiredBuild = spec.requiredBuild
            progress.observedBuild = ""
        }
    }

    public mutating func observe(_ build: String) {
        progress.observedBuild = build
    }

    public func result(for id: String) -> Observation {
        resultsByBuild[observedBuild]?[id] ?? Observation()
    }

    public var previousLater: [String] {
        var builds = Set(resultsByBuild.compactMap { build, checks in
            build != spec.requiredBuild && checks.values.contains { $0.status == .later }
                ? build : nil
        })
        if let previous = spec.previousLaterFromBuild {
            builds.insert(previous)
        }
        return builds.sorted()
    }

    private mutating func edit(_ id: String, change: (inout Observation) -> Void) {
        guard observedBuild.hasText, spec.checks.contains(where: { $0.id == id }) else { return }
        var current = result(for: id)
        change(&current)
        progress.resultsByBuild[observedBuild, default: [:]][id] = current
    }

    public mutating func mark(_ id: String, _ status: CheckStatus) {
        edit(id) { $0.status = status }
    }

    public mutating func note(_ text: String, for id: String) {
        edit(id) { $0.note = text }
    }

    public mutating func screenshot(_ digest: ContentDigest?, for id: String) {
        edit(id) {
            $0.screenshot = digest
            $0.attachmentId = nil
        }
    }

    public mutating func uploaded(
        _ attachment: AttachmentId,
        digest: ContentDigest,
        build: String,
        check: String
    ) {
        guard progress.resultsByBuild[build]?[check]?.screenshot == digest else { return }
        progress.resultsByBuild[build]?[check]?.attachmentId = attachment
    }

    public func answer(_ disposition: Disposition) -> BuildAnswer? {
        guard observedBuild.hasText, !spec.checks.isEmpty else { return nil }
        var checks: [CheckResult] = []
        for check in spec.checks {
            let observation = result(for: check.id)
            if observation.screenshot != nil, observation.attachmentId == nil {
                return nil
            }
            checks.append(CheckResult(id: check.id, result: observation.status,
                                      note: observation.note.hasText ? observation.note : nil,
                                      attachmentIds: [observation.attachmentId].compactMap(\.self)))
        }
        let answer = BuildAnswer(observedBuild: observedBuild, checks: checks,
                                 disposition: disposition)
        return spec.issues(answer).isEmpty ? answer : nil
    }
}

extension DeviceCheckEngine.Progress: ReviewProgress {
    public func merged(base: Self, theirs: Self) -> Self {
        var result = self
        result.resultsByBuild = resultsByBuild.merged(
            base: base.resultsByBuild,
            theirs: theirs.resultsByBuild
        ) { mine, original, other in
            mine.merged(base: original ?? [:], theirs: other) {
                $0.merged(base: $1 ?? DeviceCheckEngine.Observation(), theirs: $2)
            }
        }
        result.observedBuild = merge(observedBuild, base: base.observedBuild,
                                     theirs: theirs.observedBuild)
        result.requiredBuild = merge(requiredBuild, base: base.requiredBuild,
                                     theirs: theirs.requiredBuild)
        return result
    }
}

private extension DeviceCheckEngine.Observation {
    func merged(base: Self, theirs: Self) -> Self {
        var result = Self()
        result.status = merge(status, base: base.status, theirs: theirs.status)
        result.note = merge(note, base: base.note, theirs: theirs.note)
        result.screenshot = merge(screenshot, base: base.screenshot, theirs: theirs.screenshot)
        result.attachmentId = [self, theirs].first {
            $0.screenshot == result.screenshot && $0.attachmentId != nil
        }?.attachmentId
        return result
    }
}

public extension DraftFileStore {
    func saveScreenshot(_ bytes: Data) throws -> ContentDigest {
        let digest = try ContentDigest("sha256:" + SHA256.hash(data: bytes).hex)
        try account.access {
            let folder = account.directory.appending(path: "screenshots")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(component: String(digest.stringValue.suffix(64)))
            try bytes.write(to: file, options: .atomic)
        }
        return digest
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
