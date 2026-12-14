import Foundation

enum EmbeddedMetadata {
    private typealias Reader = (UInt64, Int) throws -> Data

    private struct Patch {
        let offset: UInt64
        let bytes: Data
    }

    private struct Plan {
        var range: Range<UInt64>
        var patches: [Patch] = []
    }

    static func strip(_ source: URL, to target: URL, format: String) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        let read: Reader = { offset, count in
            try input.seek(toOffset: offset)
            return try input.read(upToCount: count) ?? Data()
        }
        let plan: Plan
        switch format {
        case "m4a", "mp4", "mov", "m4v":
            plan = try Plan(range: 0 ..< size, patches: boxes(read, 0 ..< size))
        case "wav": plan = try Plan(range: 0 ..< size, patches: chunks(read, size))
        case "mp3", "aac": plan = try tags(read, size)
        default: throw InboxError.invalidMedia
        }
        try write(plan, from: input, to: target)
    }

    private static func write(_ plan: Plan, from input: FileHandle, to target: URL) throws {
        guard FileManager.default.createFile(atPath: target.path, contents: nil)
        else { throw InboxError.invalidMedia }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        try input.seek(toOffset: plan.range.lowerBound)
        var remaining = plan.range.count
        while remaining > 0 {
            let chunk = try input.read(upToCount: min(remaining, 65536)) ?? Data()
            guard !chunk.isEmpty else { throw InboxError.invalidMedia }
            try output.write(contentsOf: chunk)
            remaining -= chunk.count
        }
        for patch in plan.patches {
            try output.seek(toOffset: patch.offset - plan.range.lowerBound)
            try output.write(contentsOf: patch.bytes)
        }
    }

    private static func number(_ bytes: some Sequence<UInt8>) -> UInt64 {
        bytes.reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func blank(_ name: UInt64, as tag: String, payload: Range<UInt64>) -> [Patch] {
        [Patch(offset: name, bytes: Data(tag.utf8)),
         Patch(offset: payload.lowerBound, bytes: Data(count: payload.count))]
    }

    private static func boxes(_ read: Reader, _ range: Range<UInt64>) throws -> [Patch] {
        var patches: [Patch] = []
        var offset = range.lowerBound
        while offset + 8 <= range.upperBound {
            let header = try read(offset, 16)
            var size = number(header.prefix(4))
            var length: UInt64 = 8
            if size == 1, header.count == 16 {
                size = number(header.suffix(8))
                length = 16
            } else if size == 0 {
                size = range.upperBound - offset
            }
            guard size >= length, size <= range.upperBound - offset
            else { throw InboxError.invalidMedia }
            let payload = offset + length ..< offset + size
            switch String(bytes: header[4 ..< 8], encoding: .isoLatin1) {
            case "udta"?, "meta"?: patches += blank(offset + 4, as: "free", payload: payload)
            case "moov"?, "trak"?, "mdia"?, "minf"?: patches += try boxes(read, payload)
            default: break
            }
            offset += size
        }
        return patches
    }

    private static func chunks(_ read: Reader, _ size: UInt64) throws -> [Patch] {
        let header = try read(0, 12)
        guard header.prefix(4) == Data("RIFF".utf8), header.suffix(4) == Data("WAVE".utf8)
        else { throw InboxError.invalidMedia }
        var patches: [Patch] = []
        var offset: UInt64 = 12
        while offset + 8 <= size {
            let chunk = try read(offset, 8)
            let length = number(chunk.suffix(4).reversed())
            let end = min(offset + 8 + length, size)
            let name = String(bytes: chunk.prefix(4), encoding: .isoLatin1)
            if !["fmt ", "data", "fact"].contains(name) {
                patches += blank(offset, as: "JUNK", payload: offset + 8 ..< end)
            }
            offset = end + length % 2
        }
        return patches
    }

    private static func tags(_ read: Reader, _ size: UInt64) throws -> Plan {
        var start: UInt64 = 0
        var header = try read(start, 10)
        while header.count == 10, header.prefix(3) == Data("ID3".utf8) {
            let length = header.suffix(4).reduce(UInt64(0)) { $0 << 7 | UInt64($1 & 0x7F) }
            start += 10 + length + (header[5] & 0x10 == 0 ? 0 : 10)
            header = try read(start, 10)
        }
        var end = size
        if end >= start + 128, try read(end - 128, 3) == Data("TAG".utf8) {
            end -= 128
        }
        guard start < end else { throw InboxError.invalidMedia }
        return Plan(range: start ..< end)
    }
}
