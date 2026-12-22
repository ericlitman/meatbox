import Darwin
import Foundation
import os

extension Data.WritingOptions {
    static var meatboxAtomic: Self {
        #if os(iOS)
            [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
            .atomic
        #endif
    }
}

public enum SharedFileLock {
    public typealias BackgroundGuard = @Sendable () -> @Sendable () -> Void
    private struct Background {
        var start: BackgroundGuard = { {} }
    }

    private static let background = OSAllocatedUnfairLock(initialState: Background())

    public static func registerBackgroundGuard(_ start: @escaping BackgroundGuard) {
        background.withLock { $0.start = start }
    }

    static func protect(_ url: URL) throws {
        #if os(iOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        #endif
    }

    static func withLock<T>(at url: URL, _ operation: () throws -> T) throws -> T {
        let start = background.withLock { $0.start }
        let finish = start()
        defer { finish() }
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try protect(folder)
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        try protect(url)
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }
}
