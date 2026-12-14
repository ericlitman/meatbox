import Foundation

enum EmbeddedMetadata {
    private typealias Reader = (UInt64, Int) throws -> Data

    private struct Edit {
        let range: Range<UInt64>
        let bytes: Data
    }

    private struct Plan {
        var range: Range<UInt64>
        var edits: [Edit] = []
    }

    private static let containers = ["": "moov", "moov": "trak", "trak": "mdia", "mdia": "minf"]
    private static let containerNames = Set(containers.values)
    private static let boxMetadata: Set = ["udta", "meta", "uuid", "ilst", "XMP_", "free", "skip"]
    private static let flacPlayback: Set<UInt8> = [0, 3]
    private static let aiffPlayback: Set = ["FVER", "COMM", "SSND"]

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
            plan = try Plan(range: 0 ..< size, edits: boxes(read, 0 ..< size, parent: ""))
        case "wav": plan = try Plan(range: 0 ..< size, edits: chunks(read, size))
        case "mp3", "aac": plan = try tags(read, size)
        case "flac": plan = try flac(read, size)
        case "aiff": plan = try aiff(read, size)
        default: throw InboxError.invalidMedia
        }
        try write(plan, from: input, to: target)
    }

    private static func write(_ plan: Plan, from input: FileHandle, to target: URL) throws {
        guard FileManager.default.createFile(atPath: target.path, contents: nil)
        else { throw InboxError.invalidMedia }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var cursor = plan.range.lowerBound
        for edit in plan.edits {
            try copy(input, cursor ..< edit.range.lowerBound, to: output)
            try output.write(contentsOf: edit.bytes)
            cursor = edit.range.upperBound
        }
        try copy(input, cursor ..< plan.range.upperBound, to: output)
    }

    private static func copy(
        _ input: FileHandle,
        _ range: Range<UInt64>,
        to output: FileHandle
    ) throws {
        try input.seek(toOffset: range.lowerBound)
        var remaining = range.count
        while remaining > 0 {
            let chunk = try input.read(upToCount: min(remaining, 65536)) ?? Data()
            guard !chunk.isEmpty else { throw InboxError.invalidMedia }
            try output.write(contentsOf: chunk)
            remaining -= chunk.count
        }
    }

    private static func number(_ bytes: some Sequence<UInt8>) -> UInt64 {
        bytes.reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func field(_ data: Data, _ offset: Int, _ count: Int) -> Data {
        data.dropFirst(offset).prefix(count)
    }

    private static func blank(_ name: UInt64, as tag: String, payload: Range<UInt64>) -> [Edit] {
        [Edit(range: name ..< name + 4, bytes: Data(tag.utf8)),
         Edit(range: payload, bytes: Data(count: payload.count))]
    }

    private static func boxes(
        _ read: Reader,
        _ range: Range<UInt64>,
        parent: String
    ) throws -> [Edit] {
        var edits: [Edit] = []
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
            let name = String(bytes: field(header, 4, 4), encoding: .isoLatin1) ?? ""
            if boxMetadata.contains(name) {
                edits += blank(offset + 4, as: "free", payload: payload)
            } else if containerNames.contains(name) {
                guard containers[parent] == name else { throw InboxError.invalidMedia }
                edits += try boxes(read, payload, parent: name)
            }
            offset += size
        }
        return edits
    }

    private static func chunks(_ read: Reader, _ size: UInt64) throws -> [Edit] {
        let header = try read(0, 12)
        guard header.prefix(4) == Data("RIFF".utf8), header.suffix(4) == Data("WAVE".utf8)
        else { throw InboxError.invalidMedia }
        var edits: [Edit] = []
        var offset: UInt64 = 12
        while offset + 8 <= size {
            let chunk = try read(offset, 8)
            let length = number(chunk.suffix(4).reversed())
            let end = min(offset + 8 + length, size)
            let name = String(bytes: chunk.prefix(4), encoding: .isoLatin1)
            if !["fmt ", "data", "fact"].contains(name) {
                edits += blank(offset, as: "JUNK", payload: offset + 8 ..< end)
            }
            offset = end + length % 2
        }
        return edits
    }

    private static func tags(_ read: Reader, _ size: UInt64) throws -> Plan {
        let start = try leadingTags(read)
        let end = try trailingTags(read, from: start, to: size)
        guard start < end else { throw InboxError.invalidMedia }
        return Plan(range: start ..< end)
    }

    private static func leadingTags(_ read: Reader) throws -> UInt64 {
        var start: UInt64 = 0
        while true {
            let header = try read(start, 32)
            if header.count >= 10, header.prefix(3) == Data("ID3".utf8) {
                let length = field(header, 6, 4).reduce(UInt64(0)) { $0 << 7 | UInt64($1 & 0x7F) }
                let flags = field(header, 5, 1).first ?? 0
                start += 10 + length + (flags & 0x10 == 0 ? 0 : 10)
            } else if header.count == 32, header.prefix(8) == Data("APETAGEX".utf8) {
                start += 32 + number(field(header, 12, 4).reversed())
            } else {
                return start
            }
        }
    }

    private static func trailingTags(
        _ read: Reader,
        from start: UInt64,
        to size: UInt64
    ) throws -> UInt64 {
        var end = size
        while end > start {
            let room = end - start
            if room >= 128, try read(end - 128, 3) == Data("TAG".utf8) {
                end -= 128
                continue
            }
            let footer = try room >= 32 ? read(end - 32, 32) : Data()
            if footer.prefix(8) == Data("APETAGEX".utf8) {
                let flags = number(field(footer, 20, 4).reversed())
                let length = number(field(footer, 12, 4).reversed())
                    + (flags & 0x8000_0000 == 0 ? 0 : 32)
                guard length >= 32, length <= room else { throw InboxError.invalidMedia }
                end -= length
                continue
            }
            if room >= 15, try read(end - 9, 9) == Data("LYRICS200".utf8) {
                let digits = try String(bytes: read(end - 15, 6), encoding: .ascii)
                guard let length = digits.flatMap(UInt64.init), length + 15 <= room
                else { throw InboxError.invalidMedia }
                end -= length + 15
                continue
            }
            break
        }
        return end
    }

    private static func flac(_ read: Reader, _ size: UInt64) throws -> Plan {
        let start = try leadingTags(read)
        guard try read(start, 4) == Data("fLaC".utf8) else { throw InboxError.invalidMedia }
        var blocks: [(range: Range<UInt64>, type: UInt8)] = []
        var offset = start + 4
        var last = false
        while !last {
            let header = try read(offset, 4)
            guard let flags = header.first, header.count == 4 else { throw InboxError.invalidMedia }
            last = flags & 0x80 != 0
            let end = offset + 4 + number(header.dropFirst())
            guard flags & 0x7F != 127, end <= size else { throw InboxError.invalidMedia }
            blocks.append((offset ..< end, flags & 0x7F))
            offset = end
        }
        guard blocks.first?.type == 0,
              let final = blocks.lastIndex(where: { flacPlayback.contains($0.type) })
        else { throw InboxError.invalidMedia }
        let edits = blocks.indices.map { index in
            let block = blocks[index]
            guard flacPlayback.contains(block.type) else {
                return Edit(range: block.range, bytes: Data())
            }
            let flag: UInt8 = index == final ? 0x80 : 0
            let header = block.range.lowerBound
            return Edit(range: header ..< header + 1, bytes: Data([block.type | flag]))
        }
        return try Plan(range: start ..< trailingTags(read, from: offset, to: size), edits: edits)
    }

    private static func aiff(_ read: Reader, _ size: UInt64) throws -> Plan {
        let header = try read(0, 12)
        guard header.count == 12, header.prefix(4) == Data("FORM".utf8),
              [Data("AIFF".utf8), Data("AIFC".utf8)].contains(header.suffix(4))
        else { throw InboxError.invalidMedia }
        let form = min(8 + number(field(header, 4, 4)), size)
        var edits: [Edit] = []
        var removed: UInt64 = 0
        var offset: UInt64 = 12
        while offset + 8 <= form {
            let chunk = try read(offset, 8)
            let length = number(chunk.suffix(4))
            let end = min(offset + 8 + length + length % 2, form)
            if !aiffPlayback.contains(String(bytes: chunk.prefix(4), encoding: .isoLatin1) ?? "") {
                edits.append(Edit(range: offset ..< end, bytes: Data()))
                removed += end - offset
            }
            offset = end
        }
        let length = withUnsafeBytes(of: UInt32(form - 8 - removed).bigEndian) { Data($0) }
        return Plan(range: 0 ..< form, edits: [Edit(range: 4 ..< 8, bytes: length)] + edits)
    }
}
