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

public struct IdempotencyKey: ContractString {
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
