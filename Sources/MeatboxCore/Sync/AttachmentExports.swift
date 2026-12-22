import Foundation
@preconcurrency import UniformTypeIdentifiers

extension AttachmentStore {
    public func typedFile(
        for attachment: Attachment,
        label: String,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> URL {
        guard case let .present(media) = attachment.availability else {
            throw InboxError.invalidMedia
        }
        let name = Self.exportName(label, digest: String(media.digest.stringValue.suffix(64)),
                                   mediaType: attachment.mediaType)
        return try await export(media, name: name, progress: progress)
    }

    public func typedFile(for file: ReplyAttachment) async throws -> URL {
        try await export(file.media(), name: file.exportName, progress: { _ in })
    }

    private func export(
        _ media: PresentMedia, name: String, progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> URL {
        let lease = try await leased(media, progress: progress)
        let blob = lease.url
        let digest = blob.lastPathComponent
        let export = account.directory.appending(path: "exports").appending(component: digest)
            .appending(component: name)
        try withExtendedLifetime(lease) {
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
                    guard try Self.evict(account, limit: byteLimit,
                                         reserving: media.byteSize.value, keeping: blob)
                    else { throw InboxError.invalidMedia }
                    try manager.copyItem(at: blob, to: export)
                }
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

    static func contents(of folder: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: folder,
                                                               includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    static func copiedBytes(in export: URL, besides blob: URL) throws -> UInt128 {
        let manager = FileManager.default
        let original = try manager.attributesOfItem(atPath: blob.path)[.systemFileNumber] as? Int
        return try contents(of: export).reduce(UInt128(0)) { sum, file in
            let attributes = try manager.attributesOfItem(atPath: file.path)
            guard attributes[.systemFileNumber] as? Int != original else { return sum }
            return sum + UInt128((attributes[.size] as? NSNumber)?.uint64Value ?? 0)
        }
    }
}

extension ReplyAttachment {
    var exportName: String {
        let name = filename.replacingOccurrences(of: ":", with: "-")
        guard name.utf8.count > 255 else { return name }
        return AttachmentStore.exportName((name as NSString).deletingPathExtension,
                                          digest: String(digest.stringValue.suffix(64)),
                                          mediaType: mediaType)
    }
}

extension AttachmentStore {
    struct Entry {
        let url: URL
        let modified: Date
        let bytes: UInt128
        let export: URL?
    }

    static func entries(
        _ account: AccountDirectory,
        reserved: [String: UInt64]
    ) throws -> [Entry] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let exports = account.directory.appending(path: "exports")
        var entries: [Entry] = []
        for name in ["blobs", "partial", "playback"] {
            let folder = account.directory.appending(path: name)
            for file in try contents(of: folder) {
                let url = folder.appending(component: file.lastPathComponent)
                let values = try file.resourceValues(forKeys: keys)
                let size = UInt64(values.fileSize ?? 0)
                let export = name == "blobs"
                    ? exports.appending(component: file.lastPathComponent) : nil
                let copied = try export.map { try copiedBytes(in: $0, besides: url) } ?? 0
                let claimed = max(size, reserved[AccountDirectory.canonicalPath(url)] ?? size)
                entries.append(Entry(url: url,
                                     modified: values.contentModificationDate ?? .distantPast,
                                     bytes: UInt128(claimed) + copied, export: export))
            }
        }
        return entries
    }

    static func pruneExports(_ account: AccountDirectory, besides entries: [Entry]) throws {
        let names = Set(entries.compactMap(\.export?.lastPathComponent))
        let exports = account.directory.appending(path: "exports")
        for orphan in try contents(of: exports) where !names.contains(orphan.lastPathComponent) {
            try FileManager.default.removeItem(at: orphan)
        }
    }
}
