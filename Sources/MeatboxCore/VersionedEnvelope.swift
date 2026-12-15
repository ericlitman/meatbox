import Foundation

public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case string(String)
    case number(Decimal)
    case double(Double)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let flag = try? container.decode(Bool.self) {
            self = .bool(flag)
        } else if let text = try? container.decode(String.self) {
            self = .string(text)
        } else if let number = try? container.decode(Decimal.self) {
            self = .number(number)
        } else if let number = try? container.decode(Double.self) {
            self = .double(number)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else {
            self = try .object(container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    public subscript(_ key: String) -> JSONValue? {
        guard case let .object(fields) = self else { return nil }
        return fields[key]
    }

    public var string: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    public func canonicalJSON() throws -> String {
        switch self {
        case let .object(fields):
            let keys = fields.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            let pairs = try keys.map { key in
                try JSONValue.string(key).canonicalJSON() + ":" + fields[key]!.canonicalJSON()
            }
            return "{" + pairs.joined(separator: ",") + "}"
        case let .array(items):
            return try "[" + items.map { try $0.canonicalJSON() }.joined(separator: ",") + "]"
        default:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let text = try String(data: encoder.encode(self), encoding: .utf8) else {
                throw ContractError.invalid("UTF-8")
            }
            return text
        }
    }

    public init(encoding value: some Encodable) throws {
        self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }
}

public struct UnknownInteraction: Codable, Equatable, Sendable {
    public let kind: String
    public let rawFields: [String: JSONValue]
    public var summary: String? {
        rawFields["summary"]?.string
    }

    public init(from decoder: Decoder) throws {
        kind = try WireTag(from: decoder).kind
        var fields = try [String: JSONValue](from: decoder)
        fields.removeValue(forKey: "kind")
        rawFields = fields
    }

    public func encode(to encoder: Encoder) throws {
        var fields = rawFields
        fields["kind"] = .string(kind)
        try fields.encode(to: encoder)
    }
}

public typealias UnknownAnswer = UnknownInteraction

public struct UnsupportedEnvelope: Codable, Equatable, Sendable {
    public let schemaVersion: UInt32
    public let raw: JSONValue
    public var requestId: String? {
        raw["identity"]?["requestId"]?.string
    }

    public var title: String? {
        raw["presentation"]?["title"]?.string
    }

    public var summary: String? {
        raw["presentation"]?["summary"]?.string
    }

    public var unsupportedReason: String {
        "Upgrade to support schema version \(schemaVersion)."
    }
}

private struct Version: Decodable { let schemaVersion: UInt32 }

public extension UnsupportedEnvelope {
    init(from decoder: Decoder) throws {
        try self.init(schemaVersion: Version(from: decoder).schemaVersion,
                      raw: JSONValue(from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        try raw.encode(to: encoder)
    }
}

public enum VersionedEnvelope<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case supported(Value)
    case unsupported(UnsupportedEnvelope)

    public init(from decoder: Decoder) throws {
        let version = try Version(from: decoder).schemaVersion
        switch version {
        case 0: throw ContractError.invalid("invalid_schema_version")
        case UInt32(MeatboxRuntime.schemaVersion): self = try .supported(Value(from: decoder))
        default:
            self = try .unsupported(UnsupportedEnvelope(
                schemaVersion: version, raw: JSONValue(from: decoder)
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case let .supported(value): try value.encode(to: encoder)
        case let .unsupported(value): try value.raw.encode(to: encoder)
        }
    }
}

public typealias VersionedDecisionRequest = VersionedEnvelope<DecisionRequest>

public extension DecisionRequest {
    func canonicalContent() throws -> Data? {
        if case .unknown = interaction {
            return nil
        }
        guard case var .object(copy) = try JSONValue(encoding: presentation) else {
            throw ContractError.invalid("presentation")
        }
        copy.removeValue(forKey: "projectDisplay")
        copy.removeValue(forKey: "provenance")
        copy.removeValue(forKey: "threadUrl")
        let items = try evidence.attachments.map { attachment in
            var item: [String: JSONValue] = try [
                "id": .string(attachment.id.stringValue),
                "availability": JSONValue(encoding: attachment.availability),
            ]
            if let brief = attachment.webBrief {
                item["webBrief"] = try JSONValue(encoding: brief)
            }
            if let id = attachment.transcriptAttachmentId {
                item["transcriptAttachmentId"] = .string(id.stringValue)
            }
            return JSONValue.object(item)
        }
        var content: [String: JSONValue] = try [
            "workspaceId": .string(identity.workspaceId.stringValue),
            "projectId": .string(identity.projectId.stringValue),
            "conversationId": .string(identity.conversationId.stringValue),
            "authority": JSONValue(encoding: authority),
            "presentation": .object(copy),
            "interaction": JSONValue(encoding: interaction),
            "evidence": .array(items),
        ]
        if case let .choice(spec) = interaction, spec.comparisonManifest != nil {
            content["declaredItemCount"] = evidence.declaredItemCount.map { .number(Decimal($0)) }
        }
        return try Data(JSONValue.object(content).canonicalJSON().utf8)
    }
}
