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

public enum SharedFileLockError: Error, Equatable, Sendable {
    case backgroundSuspended
}

public struct BackgroundLockState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case open
        case expiring
        case suspended
    }

    public private(set) var phase: Phase
    public private(set) var activeSections: Int
    public private(set) var rearmAfterDrain: Bool

    public init(phase: Phase = .open, activeSections: Int = 0, rearmAfterDrain: Bool = false) {
        self.phase = phase
        self.activeSections = activeSections
        self.rearmAfterDrain = rearmAfterDrain
    }

    public var allowsAdmission: Bool {
        phase == .open
    }

    public var shouldAbortWaitingLock: Bool {
        phase != .open
    }

    public mutating func admit(hasAssertion: Bool) -> Bool {
        guard phase == .open, hasAssertion else { return false }
        activeSections += 1
        return true
    }

    public mutating func beginExpiration() -> Bool {
        rearmAfterDrain = false
        if activeSections > 0 {
            phase = .expiring
            return true
        }
        phase = .suspended
        return false
    }

    public mutating func leave() -> Bool {
        guard activeSections > 0 else { return false }
        activeSections -= 1
        if activeSections == 0, phase == .expiring {
            phase = rearmAfterDrain ? .open : .suspended
            rearmAfterDrain = false
            return true
        }
        return false
    }

    public mutating func rearm() {
        switch phase {
        case .open:
            rearmAfterDrain = false
        case .suspended:
            phase = .open
            rearmAfterDrain = false
        case .expiring:
            rearmAfterDrain = true
        }
    }
}

public final class BackgroundLockGate: @unchecked Sendable {
    public typealias ExpireHandler = @Sendable () -> Void
    public typealias EndAssertion = @Sendable () -> Void
    public typealias BeginAssertion = @Sendable (@escaping ExpireHandler) -> EndAssertion?

    struct Token: Sendable {
        let endAssertion: EndAssertion
    }

    private let condition = NSCondition()
    private var state = BackgroundLockState()
    private var drainEpoch: UInt64 = 0
    private let beginAssertion: BeginAssertion

    public init(beginAssertion: @escaping BeginAssertion) {
        self.beginAssertion = beginAssertion
    }

    public func expireAndDrain() {
        condition.lock()
        let needsDrain = state.beginExpiration()
        let epoch = drainEpoch
        condition.broadcast()
        while needsDrain, state.phase == .expiring, drainEpoch == epoch {
            condition.wait()
        }
        condition.unlock()
    }

    public func rearm() {
        condition.lock()
        state.rearm()
        while state.phase == .expiring {
            condition.wait()
        }
        condition.unlock()
    }

    var shouldAbortWaitingLock: Bool {
        condition.lock()
        defer { condition.unlock() }
        return state.shouldAbortWaitingLock
    }

    func enter() throws -> Token {
        condition.lock()
        let open = state.allowsAdmission
        condition.unlock()
        guard open else { throw SharedFileLockError.backgroundSuspended }
        guard let endAssertion = beginAssertion({ [weak self] in self?.expireAndDrain() }) else {
            throw SharedFileLockError.backgroundSuspended
        }
        condition.lock()
        let admitted = state.admit(hasAssertion: true)
        condition.unlock()
        guard admitted else {
            endAssertion()
            throw SharedFileLockError.backgroundSuspended
        }
        return Token(endAssertion: endAssertion)
    }

    func waitForLockRetry(interval: TimeInterval = 0.005) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !state.shouldAbortWaitingLock else { return false }
        _ = condition.wait(until: Date(timeIntervalSinceNow: interval))
        return !state.shouldAbortWaitingLock
    }

    func leave(_ token: Token) {
        token.endAssertion()
        condition.lock()
        if state.leave() {
            drainEpoch &+= 1
        }
        condition.broadcast()
        condition.unlock()
    }
}

public enum SharedFileLock {
    @TaskLocal static var scopedGate: BackgroundLockGate?
    private static let registeredGate =
        OSAllocatedUnfairLock<BackgroundLockGate?>(initialState: nil)

    public static func registerBackgroundGate(_ gate: BackgroundLockGate?) {
        registeredGate.withLock { $0 = gate }
    }

    private static var currentGate: BackgroundLockGate? {
        scopedGate ?? registeredGate.withLock { $0 }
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
        let gate = currentGate
        let token = try gate?.enter()
        defer {
            if let gate, let token {
                gate.leave(token)
            }
        }
        if gate?.shouldAbortWaitingLock == true {
            throw SharedFileLockError.backgroundSuspended
        }
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try protect(folder)
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        try protect(url)
        try acquireFlock(descriptor, gate: gate)
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private static func acquireFlock(_ descriptor: Int32, gate: BackgroundLockGate?) throws {
        guard let gate else {
            while flock(descriptor, LOCK_EX) != 0 {
                guard errno == EINTR else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            return
        }
        try acquireGatedFlock(descriptor, gate: gate)
    }

    private static func acquireGatedFlock(_ descriptor: Int32, gate: BackgroundLockGate) throws {
        while true {
            guard !gate.shouldAbortWaitingLock else {
                throw SharedFileLockError.backgroundSuspended
            }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                if gate.shouldAbortWaitingLock {
                    flock(descriptor, LOCK_UN)
                    throw SharedFileLockError.backgroundSuspended
                }
                return
            }
            if errno == EINTR {
                continue
            }
            guard errno == EWOULDBLOCK else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard gate.waitForLockRetry() else {
                throw SharedFileLockError.backgroundSuspended
            }
        }
    }
}
