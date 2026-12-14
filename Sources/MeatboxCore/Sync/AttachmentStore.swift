import CryptoKit
import Foundation

public actor AttachmentStore {
    private let account: AccountDirectory
    private let transport: HTTPInboxTransport
    private let byteLimit: UInt64

    public init(transport: HTTPInboxTransport, byteLimit: UInt64) throws {
        guard let account = transport.account else { throw InboxError.wrongAccount }
        self.account = account
        self.transport = transport
        self.byteLimit = byteLimit
    }

    public func file(
        for media: PresentMedia,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> URL {
        guard media.byteSize.value <= byteLimit else { throw InboxError.invalidMedia }
        let file = account.blob(media.digest)
        if try account.access({ try Self.cached(file, media: media) }) {
            return file
        }
        let temp = try await transport.download(media.digest, progress: progress)
        defer { try? FileManager.default.removeItem(at: temp) }
        try account.access {}
        try Self.verify(temp, media: media)
        try account.access {
            let folder = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if try Self.cached(file, media: media) {
                return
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
        }
        return file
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

    private func evict(in folder: URL, reserving size: UInt64) throws {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys)
        )
        let entries = try files.map { file in
            let values = try file.resourceValues(forKeys: keys)
            return (
                file,
                values.contentModificationDate ?? .distantPast,
                UInt64(values.fileSize ?? 0)
            )
        }
        var total = entries.reduce(size) { $0 + $1.2 }
        for (url, _, bytes) in entries.sorted(by: { $0.1 < $1.1 }) {
            if total <= byteLimit {
                break
            }
            try FileManager.default.removeItem(at: url)
            total -= bytes
        }
    }
}

public struct TextPreview: Equatable, Sendable {
    public static let byteLimit = 256 * 1024
    public let text: String
    public let truncated: Bool

    public init?(contentsOf file: URL, byteLimit: Int = byteLimit) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: byteLimit + 1) ?? Data()
        truncated = data.count > byteLimit
        var end = data.startIndex + min(data.count, byteLimit)
        while truncated, end > data.startIndex, data[end] & 0xC0 == 0x80 {
            end -= 1
        }
        guard let text = String(bytes: data[..<end], encoding: .utf8) else { return nil }
        self.text = text
    }
}
