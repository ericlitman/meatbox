import Foundation

public enum ContractError: Error, Equatable {
    case invalid(String)
    case unknownKind(String)
}

struct WireTag: Codable {
    let kind: String
}

public protocol ContractString: Codable, Equatable, Sendable {
    init(_ value: String) throws
    var stringValue: String { get }
}

public extension ContractString {
    init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(stringValue)
    }
}

public struct Identifier<Brand>: ContractString, Hashable {
    public let stringValue: String
    public init(_ value: String) throws {
        guard !value.isEmpty, value.utf8.allSatisfy({ (33 ... 126).contains($0) }) else {
            throw ContractError.invalid("identifier")
        }
        stringValue = value
    }
}

public enum RequestBrand {}
public typealias RequestId = Identifier<RequestBrand>
public enum WorkspaceBrand {}
public typealias WorkspaceId = Identifier<WorkspaceBrand>
public enum ProjectBrand {}
public typealias ProjectId = Identifier<ProjectBrand>
public enum ConversationBrand {}
public typealias ConversationId = Identifier<ConversationBrand>
public enum EventBrand {}
public typealias EventId = Identifier<EventBrand>
public enum AttachmentBrand {}
public typealias AttachmentId = Identifier<AttachmentBrand>
public enum ConsumerBrand {}
public typealias ConsumerId = Identifier<ConsumerBrand>
public enum DeviceBrand {}
public typealias DeviceId = Identifier<DeviceBrand>
public enum AccountBrand {}
public typealias AccountId = Identifier<AccountBrand>
public enum PublisherBrand {}
public typealias PublisherId = Identifier<PublisherBrand>
public enum AttemptBrand {}
public typealias AttemptId = Identifier<AttemptBrand>

public struct IdempotencyKey: ContractString, Hashable {
    public let stringValue: String

    public init(_ value: String) throws {
        let scalars = value.unicodeScalars
        guard scalars.first?.properties.isWhitespace == false,
              scalars.last?.properties.isWhitespace == false,
              !scalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw ContractError.invalid("idempotency key") }
        stringValue = value
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.stringValue.utf8.elementsEqual(rhs.stringValue.utf8)
    }
}

public struct SourceURL: ContractString {
    public let stringValue: String
    public let url: URL

    public init(_ value: String) throws {
        guard let parts = URLComponents(string: value, encodingInvalidCharacters: false),
              Self.isHTTPS(value, parts), let url = parts.url
        else { throw ContractError.invalid("source URL") }
        stringValue = value
        self.url = url
    }

    fileprivate static func isHTTPS(_ link: String, _ parts: URLComponents) -> Bool {
        guard link.hasPrefix("https://"), parts.host?.isEmpty == false,
              parts.percentEncodedHost?.contains("%") == false,
              parts.user == nil, parts.password == nil else { return false }
        let authority = link.dropFirst("https://".count).prefix { !"/?#".contains($0) }
        guard !authority.hasSuffix("]"), let colon = authority.lastIndex(of: ":") else {
            return true
        }
        return UInt16(authority[authority.index(after: colon)...]) != nil
    }
}

public struct ThreadURL: ContractString {
    public let stringValue: String
    public let url: URL

    public init(_ value: String) throws {
        guard value.utf8.count <= 2048,
              let parts = URLComponents(string: value, encodingInvalidCharacters: false),
              let url = parts.url,
              Self.isT3Thread(value) || (SourceURL.isHTTPS(value, parts)
                  && parts.percentEncodedPath.contains(where: { $0 != "/" }))
        else { throw ContractError.invalid("threadUrl") }
        stringValue = value
        self.url = url
    }

    static func isT3Thread(_ link: String) -> Bool {
        let prefix = "t3-thread://v2/"
        guard link.hasPrefix(prefix) else { return false }
        let ids = link.dropFirst(prefix.count)
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return ids.count == 2 && ids.allSatisfy(isCanonicalSegment)
    }

    private static func isCanonicalSegment(_ segment: Substring) -> Bool {
        guard !["", ".", ".."].contains(segment) else { return false }
        var bytes = segment.utf8
        while let byte = bytes.popFirst() {
            if isUnreserved(byte) {
                continue
            }
            guard byte == UInt8(ascii: "%"),
                  let high = bytes.popFirst().flatMap(upperHexValue),
                  let low = bytes.popFirst().flatMap(upperHexValue)
            else { return false }
            let decoded = high << 4 | low
            guard (0x21 ... 0x7E).contains(decoded), !isUnreserved(decoded) else { return false }
        }
        return true
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A") ... UInt8(ascii: "Z"), UInt8(ascii: "a") ... UInt8(ascii: "z"),
             UInt8(ascii: "0") ... UInt8(ascii: "9"):
            true
        default:
            "-._~".utf8.contains(byte)
        }
    }

    private static func upperHexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "A") ... UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}

public struct ContentDigest: ContractString, Hashable {
    public let stringValue: String

    public init(_ value: String) throws {
        guard value.wholeMatch(of: /sha256:[a-f0-9]{64}/) != nil else {
            throw ContractError.invalid("sha256")
        }
        stringValue = value
    }
}

public struct CurrencyCode: ContractString {
    public let stringValue: String

    public init(_ value: String) throws {
        guard value.wholeMatch(of: /[A-Z]{3}/) != nil else {
            throw ContractError.invalid("currency")
        }
        stringValue = value
    }
}

public struct MediaCount: Codable, Equatable, Sendable {
    public let value: UInt64

    public init(from decoder: Decoder) throws {
        value = try decoder.singleValueContainer().decode(UInt64.self)
        guard value <= Int64.max else { throw ContractError.invalid("media count") }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

public struct NormalizedPoint: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey {
        case horizontal = "x"
        case vertical = "y"
    }

    public let horizontal: Double
    public let vertical: Double

    public init(x horizontal: Double, y vertical: Double) throws {
        guard (0 ... 1).contains(horizontal), (0 ... 1).contains(vertical) else {
            throw ContractError.invalid("point")
        }
        self.horizontal = horizontal + 0.0
        self.vertical = vertical + 0.0
    }

    public init(clampingX horizontal: Double, y vertical: Double) {
        self.horizontal = min(1, max(0, horizontal)) + 0.0
        self.vertical = min(1, max(0, vertical)) + 0.0
    }

    public static let center = Self(clampingX: 0.5, y: 0.5)

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(x: container.decode(Double.self, forKey: .horizontal),
                      y: container.decode(Double.self, forKey: .vertical))
    }
}

public struct NormalizedBox: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey {
        case horizontal = "x"
        case vertical = "y"
        case width, height
    }

    public let horizontal: Double
    public let vertical: Double
    public let width: Double
    public let height: Double

    public init(x horizontal: Double, y vertical: Double, width: Double, height: Double) throws {
        let origin = try NormalizedPoint(x: horizontal, y: vertical)
        guard width > 0, height > 0, horizontal + width <= 1, vertical + height <= 1 else {
            throw ContractError.invalid("box")
        }
        self.horizontal = origin.horizontal
        self.vertical = origin.vertical
        self.width = width
        self.height = height
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(x: container.decode(Double.self, forKey: .horizontal),
                      y: container.decode(Double.self, forKey: .vertical),
                      width: container.decode(Double.self, forKey: .width),
                      height: container.decode(Double.self, forKey: .height))
    }
}

@propertyWrapper
public struct OmitEmpty<Element: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    public var wrappedValue: [Element]
    public init(wrappedValue: [Element]) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        wrappedValue = try [Element](from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try wrappedValue.encode(to: encoder)
    }
}

extension KeyedDecodingContainer {
    func decode<T>(_: OmitEmpty<T>.Type, forKey key: Key) throws -> OmitEmpty<T> {
        try contains(key) ? OmitEmpty(from: superDecoder(forKey: key)) : OmitEmpty(wrappedValue: [])
    }
}

extension KeyedEncodingContainer {
    mutating func encode(_ value: OmitEmpty<some Any>, forKey key: Key) throws {
        if !value.wrappedValue.isEmpty {
            try encode(value.wrappedValue, forKey: key)
        }
    }
}
