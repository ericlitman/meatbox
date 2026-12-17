import CryptoKit
import Foundation

struct BlobContent {
    let size: UInt64
    let digest: String

    init(_ file: URL, copyingTo output: FileHandle? = nil) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var count: UInt64 = 0
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            count += UInt64(chunk.count)
            if let output {
                guard count <= ReplyAttachment.maxBytes
                else { throw ReplyFileError.tooLarge(file.lastPathComponent, nil) }
                try output.write(contentsOf: chunk)
            }
            hash.update(data: chunk)
        }
        size = count
        digest = "sha256:" + hash.finalize().hex
    }

    func matches(_ media: PresentMedia) -> Bool {
        size == media.byteSize.value && digest == media.digest.stringValue
    }
}
