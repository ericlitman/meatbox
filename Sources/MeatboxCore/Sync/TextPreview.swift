import Foundation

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
