import CryptoKit
import Foundation
import os

public actor AttachmentStore {
    private let account: AccountDirectory
    private let transport: HTTPInboxTransport
    private let byteLimit: UInt64
    static let leases = OSAllocatedUnfairLock(initialState: [String: Int]())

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
        let blob = account.blob(media.digest)
        let hit = try account.access {
            try Self.cached(blob, size: media.byteSize.value) ? read(blob) : nil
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
        let file = try await transfer.wait(waiter)
        return try account.access { try read(file) }
    }

    public func playable(
        _ media: PresentMedia,
        variant: String,
        pathExtension: String,
        make: @Sendable (URL, URL) async throws -> Void
    ) async throws -> PlaybackLease {
        guard [variant, pathExtension].allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9]+/) != nil })
        else { throw InboxError.invalidMedia }
        let source = try await file(for: media)
        let reading = PlaybackLease(source)
        let folder = account.directory.appending(path: "playback")
        let name = "\(media.digest.stringValue.suffix(64))-\(variant)"
        let lease = PlaybackLease(folder.appending(component: name)
            .appendingPathExtension(pathExtension))
        if try account.access({ try Self.touch(lease.url) }) {
            return lease
        }
        let scratch = PlaybackLease(folder.appending(component: UUID().uuidString)
            .appendingPathExtension(pathExtension))
        do {
            try account.access {
                try FileManager.default.createDirectory(at: folder,
                                                        withIntermediateDirectories: true)
            }
            try await make(reading.url, scratch.url)
            try account.access {
                if FileManager.default.fileExists(atPath: lease.url.path) {
                    try FileManager.default.removeItem(at: scratch.url)
                } else {
                    try FileManager.default.moveItem(at: scratch.url, to: lease.url)
                }
                try Self.evict(account, limit: byteLimit)
            }
        } catch {
            try? FileManager.default.removeItem(at: scratch.url)
            throw error
        }
        return lease
    }

    static func partialFile(_ account: AccountDirectory, _ key: TransferKey) -> URL {
        account.directory.appending(path: "partial")
            .appending(component: "\(key.digest.stringValue.suffix(64))-\(key.byteSize)")
    }

    private static func cached(_ file: URL, size: UInt64) throws -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard (attributes[.size] as? NSNumber)?.uint64Value == size
        else { throw InboxError.invalidMedia }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return true
    }

    private static func touch(_ file: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return true
    }

    private struct Fetch: Sendable {
        let media: PresentMedia
        let account: AccountDirectory
        let transport: HTTPInboxTransport
        let byteLimit: UInt64

        func run(_ transfer: Transfer) async throws -> URL {
            let size = media.byteSize.value
            let blob = account.blob(media.digest)
            let partial = partialFile(account, transfer.key)
            let handle = try account.access { () throws -> FileHandle? in
                if try cached(blob, size: size) {
                    return nil
                }
                try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: partial.path) {
                    try Data().write(to: partial, options: .withoutOverwriting)
                }
                return try FileHandle(forWritingTo: partial)
            }
            guard let handle else { return blob }
            defer { try? handle.close() }
            var offset = try handle.seekToEnd()
            if offset > size {
                try account.access { try handle.truncate(atOffset: 0) }
                offset = 0
            }
            if offset < size {
                try await receive(from: offset, into: handle, transfer)
            }
            guard try verify(partial, media: media) else {
                try account.access { try handle.truncate(atOffset: 0) }
                throw InboxError.invalidMedia
            }
            try account.access {
                try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: blob.path) {
                    try FileManager.default.removeItem(at: partial)
                } else {
                    try FileManager.default.moveItem(at: partial, to: blob)
                }
                try FileManager.default.setAttributes([.modificationDate: Date()],
                                                      ofItemAtPath: blob.path)
                try evict(account, limit: byteLimit)
            }
            return blob
        }

        private func receive(
            from offset: UInt64,
            into handle: FileHandle,
            _ transfer: Transfer
        ) async throws {
            let size = media.byteSize.value
            let body = try await transport.blob(media.digest, from: offset)
            if let declared = body.declaredLength {
                let (end, overflow) = body.start.addingReportingOverflow(declared)
                guard !overflow, end == size else { throw InboxError.invalidMedia }
            }
            try account.access {
                if body.start == 0 {
                    try handle.truncate(atOffset: 0)
                }
                try handle.seek(toOffset: body.start)
            }
            var position = body.start
            transfer.report(Int64(position))
            for try await case let .data(chunk) in body.events {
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

    private static func verify(_ file: URL, media: PresentMedia) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var count: UInt64 = 0
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            count += UInt64(chunk.count)
            hash.update(data: chunk)
        }
        return count == media.byteSize.value
            && "sha256:" + hash.finalize().hex == media.digest.stringValue
    }

    private static func evict(_ account: AccountDirectory, limit: UInt64) throws {
        let protected = Set(leases.withLock { Array($0.keys) }
            + Transfer.active(in: account).map { partialFile(account, $0).path })
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        var entries: [(url: URL, values: URLResourceValues)] = []
        for name in ["blobs", "partial", "playback"] {
            let folder = account.directory.appending(path: name)
            let files: [URL]
            do {
                files = try FileManager.default.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: keys
                )
            } catch CocoaError.fileReadNoSuchFile {
                continue
            }
            for file in files {
                try entries.append((folder.appending(component: file.lastPathComponent),
                                    file.resourceValues(forKeys: Set(keys))))
            }
        }
        var total = entries.reduce(0) { $0 + UInt64($1.values.fileSize ?? 0) }
        let oldest = entries.sorted {
            ($0.values.contentModificationDate ?? .distantPast)
                < ($1.values.contentModificationDate ?? .distantPast)
        }
        for entry in oldest where total > limit {
            guard !protected.contains(entry.url.path) else { continue }
            try FileManager.default.removeItem(at: entry.url)
            total -= UInt64(entry.values.fileSize ?? 0)
        }
    }
}

public final class PlaybackLease: Sendable {
    public let url: URL

    init(_ url: URL) {
        self.url = url
        AttachmentStore.leases.withLock { $0[url.path, default: 0] += 1 }
    }

    deinit {
        AttachmentStore.leases.withLock { [path = url.path] leases in
            leases[path] = leases[path].flatMap { $0 > 1 ? $0 - 1 : nil }
        }
    }
}

struct TransferKey: Hashable {
    let account: String
    let digest: ContentDigest
    let byteSize: UInt64
}

final class Transfer: Sendable {
    private struct State {
        var members: Set<UUID> = []
        var waiting: [UUID: CheckedContinuation<URL, any Error>] = [:]
        var cancelled: Set<UUID> = []
        var observers: [UUID: @Sendable (Int64) -> Void] = [:]
        var result: Result<URL, any Error>?
        var task: Task<Void, Never>?
        var abandoned = false
        var received: Int64 = 0
    }

    private static let registry = OSAllocatedUnfairLock(initialState: [TransferKey: Transfer]())
    let key: TransferKey
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(key: TransferKey) {
        self.key = key
    }

    static func join(
        _ key: TransferKey,
        waiter: UUID,
        progress: @escaping @Sendable (Int64) -> Void,
        work: @escaping @Sendable (Transfer) async throws -> URL
    ) -> Transfer {
        let (transfer, received) = registry.withLock { entries in
            let previous = entries[key]
            if let previous, let received = previous.admit(waiter, progress) {
                return (previous, received)
            }
            let created = Transfer(key: key)
            _ = created.admit(waiter, progress)
            entries[key] = created
            created.start(after: previous?.state.withLock { $0.task }, work)
            return (created, Int64(0))
        }
        if received > 0 {
            progress(received)
        }
        return transfer
    }

    static func active(in account: AccountDirectory) -> [TransferKey] {
        registry.withLock { $0.keys.filter { $0.account == account.key } }
    }

    func wait(_ waiter: UUID) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let outcome = state.withLock { current -> Result<URL, any Error>? in
                    if current.cancelled.remove(waiter) != nil {
                        return .failure(CancellationError())
                    }
                    if let result = current.result {
                        return result
                    }
                    current.waiting[waiter] = continuation
                    return nil
                }
                if let outcome {
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            leave(waiter)
        }
    }

    func report(_ count: Int64) {
        let observers = state.withLock { current in
            current.received = count
            return Array(current.observers.values)
        }
        for observer in observers {
            observer(count)
        }
    }

    private func admit(
        _ waiter: UUID,
        _ progress: @escaping @Sendable (Int64) -> Void
    ) -> Int64? {
        state.withLock { current in
            guard !current.abandoned, current.result == nil else { return nil }
            current.members.insert(waiter)
            current.observers[waiter] = progress
            return current.received
        }
    }

    private func start(
        after previous: Task<Void, Never>?,
        _ work: @escaping @Sendable (Transfer) async throws -> URL
    ) {
        let task = Task {
            await previous?.value
            let result: Result<URL, any Error>
            do {
                result = try await .success(work(self))
            } catch {
                result = .failure(error)
            }
            finish(result)
        }
        state.withLock { $0.task = task }
    }

    private func leave(_ waiter: UUID) {
        let (continuation, task) = state.withLock { current in
            guard current.members.remove(waiter) != nil else {
                return (CheckedContinuation<URL, any Error>?.none, Task<Void, Never>?.none)
            }
            current.observers[waiter] = nil
            let continuation = current.waiting.removeValue(forKey: waiter)
            if continuation == nil {
                current.cancelled.insert(waiter)
            }
            guard current.members.isEmpty, current.result == nil else { return (continuation, nil) }
            current.abandoned = true
            return (continuation, current.task)
        }
        continuation?.resume(throwing: CancellationError())
        task?.cancel()
    }

    private func finish(_ result: Result<URL, any Error>) {
        let waiting = state.withLock { current in
            current.result = result
            current.members.removeAll()
            current.observers.removeAll()
            defer { current.waiting.removeAll() }
            return Array(current.waiting.values)
        }
        Self.registry.withLock { entries in
            if entries[key] === self {
                entries[key] = nil
            }
        }
        for continuation in waiting {
            continuation.resume(with: result)
        }
    }
}
