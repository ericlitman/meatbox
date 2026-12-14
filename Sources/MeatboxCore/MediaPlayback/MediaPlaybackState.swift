import Foundation

public struct MediaPlaybackState: Equatable, Sendable {
    public static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]
    public private(set) var isPlaying = false
    public private(set) var selectedRate: Float = 1
    public private(set) var playheadMs: Int64
    public var durationMs: Int64?

    public init(playheadMs: Int64 = 0, rate: Float = 1) {
        self.playheadMs = max(0, playheadMs)
        selectRate(rate)
    }

    public mutating func play() {
        isPlaying = true
    }

    public mutating func pause() {
        isPlaying = false
    }

    public mutating func selectRate(_ rate: Float) {
        if Self.rates.contains(rate) {
            selectedRate = rate
        }
    }

    public mutating func seek(to time: Int64) {
        playheadMs = max(0, min(durationMs ?? .max, time))
    }

    public mutating func skip(forward: Bool) {
        seek(to: forward ? min(playheadMs, .max - 10000) + 10000 : playheadMs - 10000)
    }
}

extension MediaCount {
    init(milliseconds: Int64) {
        value = UInt64(max(0, milliseconds))
    }
}

public struct PlayheadAnchor: Equatable, Sendable {
    public let itemId: String
    public let attachmentDigest: ContentDigest
    public let playheadMs: MediaCount?
    public let point: NormalizedPoint?
}
