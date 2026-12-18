import CryptoKit
import Foundation
import os

public actor AttachmentStore {
    let account: AccountDirectory
    private enum Source {
        case server(HTTPInboxTransport)
        case fixtures(URL)
    }

    private let source: Source
    let byteLimit: UInt64
    let link: @Sendable (URL, URL) throws -> Void
    static let leases = OSAllocatedUnfairLock(initialState: [String: Int]())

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
        source = .server(transport)
        self.byteLimit = byteLimit
        self.link = link
    }

    public init(fixturesAt source: URL, account: AccountDirectory) {
        self.account = account
        self.source = .fixtures(source.deletingLastPathComponent().appending(path: "blobs"))
        byteLimit = .max
        link = { try FileManager.default.linkItem(at: $0, to: $1) }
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

    public func brief(
        for item: Attachment, request: DecisionRequest, byteLimit: UInt64 = .max
    ) async throws -> WebBriefPolicy {
        guard request.authority.recipientId == account.accountId
        else { throw InboxError.wrongAccount }
        guard request.evidence.attachments.contains(item), !request.blinded || item.blindSafe,
              case let .present(media) = item.availability else { throw InboxError.invalidMedia }
        guard media.byteSize.value <= byteLimit else { throw WebBriefPolicy.Failure.tooLarge }
        let html = try await stored(media, progress: { _ in }, read: {
            try WebBriefPolicy.read($0, byteLimit: byteLimit)
        })
        try Task.checkCancellation()
        return try WebBriefPolicy(request: request, attachmentId: item.id, html: html)
    }

    public func preview(
        for media: PresentMedia,
        byteLimit: Int = TextPreview.byteLimit,
        progress: @escaping @Sendable (Int64) -> Void = { _ in }
    ) async throws -> TextPreview? {
        try await stored(media, progress: progress) {
            try TextPreview(contentsOf: $0, byteLimit: byteLimit)
        }
    }

    private func stored<Value: Sendable>(
        _ media: PresentMedia,
        progress: @escaping @Sendable (Int64) -> Void,
        read: (URL) throws -> Value
    ) async throws -> Value {
        let lease = try await leased(media, progress: progress)
        return try withExtendedLifetime(lease) {
            try account.access { try read(lease.url) }
        }
    }

    public func lease(for media: PresentMedia) async throws -> PlaybackLease {
        try await leased(media, progress: { _ in })
    }

    func leased(
        _ media: PresentMedia,
        progress: @escaping @Sendable (Int64) -> Void
    ) async throws -> PlaybackLease {
        guard media.byteSize.value <= byteLimit else { throw InboxError.invalidMedia }
        let transport: HTTPInboxTransport
        switch source {
        case let .server(client):
            transport = client
        case let .fixtures(fixtureDirectory):
            let url = fixtureDirectory
                .appending(component: String(media.digest.stringValue.suffix(64)))
            guard try BlobContent(url).matches(media) else { throw InboxError.invalidMedia }
            return PlaybackLease(url)
        }
        let blob = account.blob(media.digest)
        let hit = try account.access {
            try Self.cached(blob, media: media) ? PlaybackLease(blob) : nil
        }
        if let hit {
            return hit
        }
        let key = TransferKey(account: account.key, digest: media.digest,
                              byteSize: media.byteSize.value)
        let waiter = UUID()
        let fetch = Fetch(media: media, account: account, transport: transport,
                          byteLimit: byteLimit)
        let transfer = Transfer.join(key, waiter: waiter, progress: progress) {
            try await fetch.run($0)
        }
        return try await transfer.wait(waiter)
    }

    public func playable(
        _ media: PresentMedia,
        variant: String,
        pathExtension: String,
        refresh: Bool = false,
        make: @Sendable (URL, URL) async throws -> Void
    ) async throws -> PlaybackLease {
        guard [variant, pathExtension].allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9]+/) != nil })
        else { throw InboxError.invalidMedia }
        let folder = account.directory.appending(path: "playback")
        let name = "\(media.digest.stringValue.suffix(64))-\(variant)"
        let lease = PlaybackLease(folder.appending(component: name)
            .appendingPathExtension(pathExtension))
        let reused = try account.access { () throws -> Bool in
            let stale = refresh && Self.leaseCount(lease.url) == 1
            if stale, FileManager.default.fileExists(atPath: lease.url.path) {
                try FileManager.default.removeItem(at: lease.url)
            }
            return try Self.touch(lease.url)
        }
        if reused {
            return lease
        }
        let scratch = PlaybackLease(folder.appending(component: UUID().uuidString)
            .appendingPathExtension(pathExtension))
        do {
            try account.access {
                try FileManager.default.createDirectory(at: folder,
                                                        withIntermediateDirectories: true)
            }
            try await convert(media, into: scratch.url, make: make)
            try account.access {
                if FileManager.default.fileExists(atPath: lease.url.path) {
                    try FileManager.default.removeItem(at: scratch.url)
                } else {
                    try FileManager.default.moveItem(at: scratch.url, to: lease.url)
                }
                guard try Self.evict(account, limit: byteLimit) else {
                    if Self.leaseCount(lease.url) == 1 {
                        try FileManager.default.removeItem(at: lease.url)
                    }
                    throw InboxError.invalidMedia
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: scratch.url)
            throw error
        }
        return lease
    }

    private func convert(
        _ media: PresentMedia,
        into scratch: URL,
        make: @Sendable (URL, URL) async throws -> Void
    ) async throws {
        let reading = try await leased(media, progress: { _ in })
        try await make(reading.url, scratch)
        withExtendedLifetime(reading) {}
    }

    static func partialFile(_ account: AccountDirectory, _ key: TransferKey) -> URL {
        account.directory.appending(path: "partial")
            .appending(component: "\(key.digest.stringValue.suffix(64))-\(key.byteSize)")
    }

    private static func cached(_ file: URL, media: PresentMedia) throws -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        let content = try BlobContent(file)
        guard content.digest == media.digest.stringValue else {
            guard !leased(file) else { throw InboxError.invalidMedia }
            try FileManager.default.removeItem(at: file)
            return false
        }
        guard content.size == media.byteSize.value else { throw InboxError.invalidMedia }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return true
    }

    private static func leaseCount(_ file: URL) -> Int {
        let path = AccountDirectory.canonicalPath(file)
        return leases.withLock { $0[path] ?? 0 }
    }

    private static func leased(_ file: URL) -> Bool {
        leaseCount(file) > 0
    }

    private static func touch(_ file: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return true
    }

    static func evict(
        _ account: AccountDirectory,
        limit: UInt64,
        reserving: UInt64 = 0,
        keeping kept: URL? = nil
    ) throws -> Bool {
        let reserved = Dictionary(
            Transfer.active(in: account).map {
                (AccountDirectory.canonicalPath(partialFile(account, $0)), $0.byteSize)
            },
            uniquingKeysWith: max
        )
        let protected = Set(leases.withLock { Array($0.keys) } + Array(reserved.keys)
            + [kept.map(AccountDirectory.canonicalPath)].compactMap(\.self))
        let entries = try Self.entries(account, reserved: reserved)
        let isProtected = { (entry: Entry) in
            protected.contains(AccountDirectory.canonicalPath(entry.url))
        }
        let protectedBytes = entries.filter(isProtected).reduce(UInt128(0)) { $0 + $1.bytes }
        guard protectedBytes + UInt128(reserving) <= UInt128(limit) else { return false }
        try pruneExports(account, besides: entries)
        var total = entries.reduce(UInt128(reserving)) { $0 + $1.bytes }
        let oldest = entries.sorted { $0.modified < $1.modified }
        for entry in oldest where total > UInt128(limit) && !isProtected(entry) {
            try FileManager.default.removeItem(at: entry.url)
            if let export = entry.export, FileManager.default.fileExists(atPath: export.path) {
                try FileManager.default.removeItem(at: export)
            }
            total -= entry.bytes
        }
        return total <= UInt128(limit)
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

extension AttachmentStore {
    private struct Fetch: Sendable {
        let media: PresentMedia
        let account: AccountDirectory
        let transport: HTTPInboxTransport
        let byteLimit: UInt64

        func run(_ transfer: Transfer) async throws -> PlaybackLease {
            let size = media.byteSize.value
            let blob = account.blob(media.digest)
            let partial = partialFile(account, transfer.key)
            if let hit = try account.access({
                try cached(blob, media: media) ? PlaybackLease(blob) : nil
            }) {
                return hit
            }
            let handle = try account.access { () throws -> FileHandle in
                try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: partial.path) {
                    try Data().write(to: partial, options: .withoutOverwriting)
                }
                return try FileHandle(forWritingTo: partial)
            }
            defer { try? handle.close() }
            var offset = try handle.seekToEnd()
            if offset > size {
                try account.access { try handle.truncate(atOffset: 0) }
                offset = 0
            }
            if offset < size {
                try await receive(from: offset, into: handle, partial: partial, transfer)
            }
            guard try BlobContent(partial).matches(media) else {
                try account.access { try handle.truncate(atOffset: 0) }
                throw InboxError.invalidMedia
            }
            return try account.access { try install(partial, as: blob) }
        }

        private func install(_ partial: URL, as blob: URL) throws -> PlaybackLease {
            try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: blob.path) {
                try FileManager.default.removeItem(at: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: blob)
            }
            try FileManager.default.setAttributes([.modificationDate: Date()],
                                                  ofItemAtPath: blob.path)
            guard try evict(account, limit: byteLimit, keeping: blob) else {
                if !leased(blob) {
                    try FileManager.default.removeItem(at: blob)
                }
                throw InboxError.invalidMedia
            }
            return PlaybackLease(blob)
        }

        private func receive(
            from offset: UInt64,
            into handle: FileHandle,
            partial: URL,
            _ transfer: Transfer
        ) async throws {
            let size = media.byteSize.value
            let body = try await transport.blob(media.digest, from: offset)
            if let declared = body.declaredLength {
                let (end, overflow) = body.start.addingReportingOverflow(declared)
                guard !overflow, end == size else { throw InboxError.invalidMedia }
            }
            try account.access {
                guard try evict(account, limit: byteLimit) else {
                    try FileManager.default.removeItem(at: partial)
                    throw InboxError.invalidMedia
                }
                if body.start == 0 {
                    try handle.truncate(atOffset: 0)
                }
                try handle.seek(toOffset: body.start)
            }
            var position = body.start
            transfer.report(Int64(position))
            try await body.forEachChunk { chunk in
                guard UInt64(chunk.count) <= size - position else {
                    try account.access { try handle.truncate(atOffset: 0) }
                    throw InboxError.invalidMedia
                }
                try account.access { try handle.write(contentsOf: chunk) }
                position += UInt64(chunk.count)
                transfer.report(Int64(position))
            }
            try Task.checkCancellation()
            guard position == size else { throw URLError(.networkConnectionLost) }
        }
    }
}
