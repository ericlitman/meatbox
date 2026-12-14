import CryptoKit
import Foundation
@preconcurrency import UniformTypeIdentifiers

public actor AttachmentStore {
    private let account: AccountDirectory
    private let transport: HTTPInboxTransport
    private let byteLimit: UInt64
    private let link: @Sendable (URL, URL) throws -> Void

    public init(transport: HTTPInboxTransport, byteLimit: UInt64) throws {
        try self.init(transport: transport, byteLimit: byteLimit) {
            try FileManager.default.linkItem(at: $0, to: $1)
        }
    }

    init(
        transport: HTTPInboxTransport,
        byteLimit: UInt64,
        link: @escaping @Sendable (URL, URL) throws -> Void
    ) throws {
        guard let account = transport.account else { throw InboxError.wrongAccount }
        self.account = account
        self.transport = transport
        self.byteLimit = byteLimit
        self.link = link
    }

    public func file(
        for media: PresentMedia,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> URL {
        try await stored(media, progress: progress) { $0 }
    }

    public func data(for media: PresentMedia) async throws -> Data {
        try await stored(media, progress: { _ in }, read: { try Data(contentsOf: $0) })
    }

    private func stored<Value: Sendable>(
        _ media: PresentMedia,
        progress: @escaping @Sendable (Int64) -> Void,
        read: (URL) throws -> Value
    ) async throws -> Value {
        guard media.byteSize.value <= byteLimit else { throw InboxError.invalidMedia }
        let file = account.blob(media.digest)
        let hit = try account.access { try Self.cached(file, media: media) ? read(file) : nil }
        if let hit {
            return hit
        }
        let temp = try await transport.download(media.digest, progress: progress)
        defer { try? FileManager.default.removeItem(at: temp) }
        try account.access {}
        try Self.verify(temp, media: media)
        return try account.access {
            let folder = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if try Self.cached(file, media: media) {
                return try read(file)
            }
            try evict(in: folder, reserving: media.byteSize.value)
            let staged = folder.appending(component: UUID().uuidString)
            try FileManager.default.moveItem(at: temp, to: staged)
            defer { try? FileManager.default.removeItem(at: staged) }
            try FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: staged.path
            )
            try FileManager.default.moveItem(at: staged, to: file)
            return try read(file)
        }
    }

    public func typedFile(
        for attachment: Attachment,
        label: String,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> URL {
        guard case let .present(media) = attachment.availability else {
            throw InboxError.invalidMedia
        }
        let blob = try await file(for: media, progress: progress)
        let digest = blob.lastPathComponent
        let export = account.directory.appending(path: "exports").appending(component: digest)
            .appending(component: Self.exportName(label, digest: digest,
                                                  mediaType: attachment.mediaType))
        try account.access {
            let manager = FileManager.default
            let ids = [export, blob].map {
                (try? manager.attributesOfItem(atPath: $0.path))?[.systemFileNumber] as? Int
            }
            guard ids[0] == nil || ids[0] != ids[1] else { return }
            try manager.createDirectory(at: export.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)
            if ids[0] != nil {
                try manager.removeItem(at: export)
            }
            do {
                try link(blob, export)
            } catch {
                try evict(in: blob.deletingLastPathComponent(),
                          reserving: media.byteSize.value, keeping: blob)
                try manager.copyItem(at: blob, to: export)
            }
        }
        return export
    }

    static func exportName(_ label: String, digest: String, mediaType: String) -> String {
        var stem = label.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while stem.utf8.count > 200 {
            stem.removeLast()
        }
        if stem.isEmpty {
            stem = String(digest.prefix(12))
        }
        let type = mediaType.split(separator: ";").first.map(String.init) ?? mediaType
        let suffix = UTType(mimeType: type.trimmingCharacters(in: .whitespaces).lowercased())?
            .preferredFilenameExtension ?? "bin"
        return "\(stem).\(suffix)"
    }

    private static func cached(_ file: URL, media: PresentMedia) throws -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        do {
            try verify(file, media: media)
        } catch InboxError.invalidMedia {
            try FileManager.default.removeItem(at: file)
            return false
        }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return true
    }

    static func verify(_ file: URL, media: PresentMedia) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var count: UInt64 = 0
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            count += UInt64(chunk.count)
            hash.update(data: chunk)
        }
        guard count == media.byteSize.value,
              "sha256:" + hash.finalize().hex == media.digest.stringValue
        else { throw InboxError.invalidMedia }
    }

    private func evict(
        in folder: URL, reserving size: UInt64, keeping kept: URL? = nil
    ) throws {
        let manager = FileManager.default
        let exports = account.directory.appending(path: "exports")
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = try manager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys)
        )
        let entries = try files.map { file in
            let values = try file.resourceValues(forKeys: keys)
            let export = exports.appending(component: file.lastPathComponent)
            return try (
                file,
                export,
                values.contentModificationDate ?? .distantPast,
                UInt64(values.fileSize ?? 0) + Self.copiedBytes(in: export, besides: file)
            )
        }
        let keptBytes = entries.first { $0.0.lastPathComponent == kept?.lastPathComponent }?.3 ?? 0
        guard keptBytes <= byteLimit, size <= byteLimit - keptBytes else {
            throw InboxError.invalidMedia
        }
        let names = Set(files.map(\.lastPathComponent))
        let orphans = try Self.contents(of: exports).filter {
            !names.contains($0.lastPathComponent)
        }
        for orphan in orphans {
            try manager.removeItem(at: orphan)
        }
        var total = entries.reduce(size) { $0 + $1.3 }
        let removable = entries.sorted { $0.2 < $1.2 }
            .filter { $0.0.lastPathComponent != kept?.lastPathComponent }
        for (blob, export, _, bytes) in removable {
            if total <= byteLimit {
                break
            }
            try manager.removeItem(at: blob)
            if manager.fileExists(atPath: export.path) {
                try manager.removeItem(at: export)
            }
            total -= bytes
        }
    }

    private static func contents(of folder: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: folder,
                                                               includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    private static func copiedBytes(in export: URL, besides blob: URL) throws -> UInt64 {
        let manager = FileManager.default
        let original = try manager.attributesOfItem(atPath: blob.path)[.systemFileNumber] as? Int
        return try contents(of: export).reduce(0) { sum, file in
            let attributes = try manager.attributesOfItem(atPath: file.path)
            guard attributes[.systemFileNumber] as? Int != original else { return sum }
            return sum + ((attributes[.size] as? NSNumber)?.uint64Value ?? 0)
        }
    }
}

public struct TextPreview: Equatable, Sendable {
    public static let byteLimit = 256 * 1024
    public let text: String
    public let truncated: Bool

    public init?(contentsOf file: URL, byteLimit: Int = byteLimit) throws {
        guard byteLimit >= 0 else { throw InboxError.invalidMedia }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: byteLimit < .max ? byteLimit + 1 : .max) ?? Data()
        truncated = data.count > byteLimit
        var end = data.startIndex + min(data.count, byteLimit)
        while truncated, end > data.startIndex, data[end] & 0xC0 == 0x80 {
            end -= 1
        }
        guard let text = String(bytes: data[..<end], encoding: .utf8) else { return nil }
        self.text = text
    }
}
