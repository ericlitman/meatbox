import Foundation
import UniformTypeIdentifiers

public enum ReplyFileError: LocalizedError {
    case tooLarge(String, Int64?)
    case duplicate(String)
    case unreadable(String?)

    public var errorDescription: String? {
        switch self {
        case let .tooLarge(name, size):
            if let size {
                let formatted = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                return "“\(name)” is \(formatted) and wasn’t attached. Choose a file up to 100 MB."
            }
            return "“\(name)” wasn’t attached. Choose a file up to 100 MB."
        case let .duplicate(name):
            return "“\(name)” is already attached."
        case let .unreadable(name):
            if let name, !name.isEmpty {
                return "Couldn’t read “\(name)”. Choose another file."
            }
            return "Couldn’t read this file. Choose another file."
        }
    }
}

public extension DraftFileStore {
    private func folder(_ id: RequestId) -> URL {
        account.drafts(id).appending(path: "reply-files")
    }

    private func localFile(_ digest: ContentDigest, for id: RequestId) -> URL {
        folder(id).appending(component: account.blob(digest).lastPathComponent)
    }

    private func previewFolder(_ digest: ContentDigest, for id: RequestId) -> URL {
        folder(id).appending(component: "previews")
            .appending(component: account.blob(digest).lastPathComponent)
    }

    func importReplyFile(
        _ source: URL, for id: RequestId
    ) throws -> (file: ReplyAttachment, hold: UUID) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                source.stopAccessingSecurityScopedResource()
            }
        }
        let name = source.lastPathComponent
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw ReplyFileError.unreadable(name) }
        if let size = values.fileSize, size > ReplyAttachment.maxBytes {
            throw ReplyFileError.tooLarge(name, Int64(size))
        }
        let manager = FileManager.default
        let root = folder(id)
        let temp = root.appending(component: UUID().uuidString)
        try account.access {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: temp, options: .withoutOverwriting)
        }
        defer { try? manager.removeItem(at: temp) }
        let output = try FileHandle(forWritingTo: temp)
        defer { try? output.close() }
        let blob = try BlobContent(source, copyingTo: output)
        try output.synchronize()
        let type = UTType(filenameExtension: source.pathExtension)?.preferredMIMEType
        let file = try ReplyAttachment(digest: ContentDigest(blob.digest),
                                       filename: name,
                                       mediaType: type ?? "application/octet-stream",
                                       byteSize: Int64(blob.size))
        guard file.isValid else { throw ReplyFileError.unreadable(name) }
        let hold = UUID()
        setReplyFileReferences([file.digest], for: id, token: hold)
        do {
            try account.access { try install(temp, at: localFile(file.digest, for: id)) }
        } catch {
            setReplyFileReferences([], for: id, token: hold)
            throw error
        }
        return (file, hold)
    }

    func setReplyFileReferences(_ digests: Set<ContentDigest>, for id: RequestId, token: UUID) {
        references.withLock { $0[token] = digests.isEmpty ? nil : (id, digests) }
    }

    func replyFile(_ file: ReplyAttachment, for id: RequestId) throws -> URL {
        let local = localFile(file.digest, for: id)
        let url = try account.access {
            FileManager.default.fileExists(atPath: local.path) ? local : account.blob(file.digest)
        }
        return try verified(url, file)
    }

    func replyPreview(_ file: ReplyAttachment, for id: RequestId) throws -> URL {
        let source = try verified(localFile(file.digest, for: id), file)
        let preview = previewFolder(file.digest, for: id).appending(component: file.exportName)
        try account.access {
            let manager = FileManager.default
            let ids = [preview, source].map {
                (try? manager.attributesOfItem(atPath: $0.path))?[.systemFileNumber] as? Int
            }
            guard ids[0] == nil || ids[0] != ids[1] else { return }
            try manager.createDirectory(at: preview.deletingLastPathComponent(),
                                        withIntermediateDirectories: true)
            if ids[0] != nil {
                try manager.removeItem(at: preview)
            }
            try manager.linkItem(at: source, to: preview)
        }
        return preview
    }

    private func verified(_ url: URL, _ file: ReplyAttachment) throws -> URL {
        let media = try file.media()
        guard try account.access({ FileManager.default.fileExists(atPath: url.path) }),
              try BlobContent(url).matches(media) else { throw InboxError.invalidMedia }
        return url
    }

    private func install(_ source: URL, at target: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: target.path) {
            _ = try manager.replaceItemAt(target, withItemAt: source)
        } else {
            try manager.moveItem(at: source, to: target)
        }
    }

    internal func promote(_ files: [ReplyAttachment], for id: RequestId) {
        let manager = FileManager.default
        for file in files {
            let cached = account.blob(file.digest)
            let local = localFile(file.digest, for: id)
            let preview = previewFolder(file.digest, for: id)
            try? account.access {
                if manager.fileExists(atPath: preview.path) {
                    try manager.removeItem(at: preview)
                }
                guard manager.fileExists(atPath: local.path) else { return }
                try manager.createDirectory(at: cached.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
                try install(local, at: cached)
            }
        }
    }

    internal func pruneReplyFiles(
        _ digests: Set<ContentDigest>, for id: RequestId, keeping journal: Set<ContentDigest>
    ) {
        guard !digests.isEmpty else { return }
        let manager = FileManager.default
        try? account.access {
            var keep = journal.union(references.withLock {
                Set($0.values.filter { $0.0 == id }.flatMap(\.1))
            })
            for base in try manager.contentsOfDirectory(atPath: account.drafts(id).path) {
                guard let revision = UInt32(base),
                      let record = try account.load(LocalDraftRecord.self,
                                                    at: account.draft(id, revision: revision))
                else { continue }
                let drafts = [record.draft] + record.conflictBranches.map(\.draft)
                keep.formUnion(drafts.flatMap(\.replyAttachments).map(\.digest))
            }
            let stale = digests.subtracting(keep).flatMap {
                [localFile($0, for: id), previewFolder($0, for: id)]
            }
            for url in stale where manager.fileExists(atPath: url.path) {
                try manager.removeItem(at: url)
            }
        }
    }
}
