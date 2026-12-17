import Foundation

public struct Timestamp: ContractString, Comparable, Hashable {
    public let unixSeconds: Int64
    public let nanoseconds: UInt32

    public init(_ value: String) throws {
        let pattern = /(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):([0-5]\d)(?:\.(\d{1,9}))?Z/
        guard value.utf8.allSatisfy({ $0 < 128 }), let match = value.wholeMatch(of: pattern),
              let year = Int32(match.1), let month = Int32(match.2), let day = Int32(match.3),
              let hour = Int32(match.4), let minute = Int32(match.5), let second = Int32(match.6)
        else { throw ContractError.invalid("timestamp") }
        var components = tm()
        components.tm_year = year - 1900
        components.tm_mon = month - 1
        components.tm_mday = day
        components.tm_hour = hour
        components.tm_min = minute
        components.tm_sec = second
        unixSeconds = Int64(timegm(&components))
        let digits = String(match.7 ?? "")
        nanoseconds = UInt32(digits.padding(toLength: 9, withPad: "0", startingAt: 0)) ?? 0
        guard stringValue.prefix(19) == value.prefix(19) else {
            throw ContractError.invalid("calendar date")
        }
    }

    public var stringValue: String {
        var seconds = time_t(unixSeconds)
        var parts = tm()
        gmtime_r(&seconds, &parts)
        let whole = String(format: "%04d-%02d-%02dT%02d:%02d:%02d",
                           parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday,
                           parts.tm_hour, parts.tm_min, parts.tm_sec)
        guard nanoseconds != 0 else { return whole + "Z" }
        var fraction = String(format: "%09u", nanoseconds)
        while fraction.last == "0" {
            fraction.removeLast()
        }
        return whole + "." + fraction + "Z"
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.unixSeconds, lhs.nanoseconds) < (rhs.unixSeconds, rhs.nanoseconds)
    }
}

public struct DecimalAmount: ContractString, Comparable {
    public let unscaled: Int64
    public let scale: UInt8

    public init(_ value: String) throws {
        guard value.wholeMatch(of: /-?(0|[1-9]\d*)(\.\d+)?/) != nil,
              let number = Int64(value.filter { $0 != "." }),
              number != 0 || !value.hasPrefix("-"),
              let places = UInt8(exactly: value.split(separator: ".").dropFirst().first?.count ?? 0)
        else { throw ContractError.invalid("decimal") }
        unscaled = number
        scale = places
    }

    public var stringValue: String {
        let digits = String(unscaled.magnitude)
        let places = Int(scale)
        let sign = unscaled < 0 ? "-" : ""
        guard places != 0 else { return sign + digits }
        let padded = String(repeating: "0", count: max(0, places + 1 - digits.count)) + digits
        return sign + padded.dropLast(places) + "." + padded.suffix(places)
    }

    private func aligned(to places: UInt8) -> String {
        String(unscaled.magnitude) + String(repeating: "0", count: Int(places - scale))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.unscaled == 0 || rhs.unscaled == 0 {
            return lhs.unscaled == rhs.unscaled
        }
        let places = max(lhs.scale, rhs.scale)
        return lhs.unscaled.signum() == rhs.unscaled.signum()
            && lhs.aligned(to: places) == rhs.aligned(to: places)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.unscaled.signum() != rhs.unscaled.signum() {
            return lhs.unscaled < rhs.unscaled
        }
        if lhs.unscaled == 0 {
            return false
        }
        let places = max(lhs.scale, rhs.scale)
        let left = lhs.aligned(to: places)
        let right = rhs.aligned(to: places)
        let lhsKey = (left.count, left)
        let rhsKey = (right.count, right)
        return lhs.unscaled < 0 ? lhsKey > rhsKey : lhsKey < rhsKey
    }
}

public struct MoneyAmount: Codable, Equatable, Sendable {
    public let currency: CurrencyCode
    public let amount: DecimalAmount

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        currency = try container.decode(CurrencyCode.self, forKey: .currency)
        amount = try container.decode(DecimalAmount.self, forKey: .amount)
        guard amount.unscaled >= 0 else { throw ContractError.invalid("negative money") }
    }

    public var formatted: String {
        let amount = amount.stringValue
        return currency.stringValue == "USD" ? "$" + amount : "\(currency.stringValue) \(amount)"
    }
}

public struct MeasuredQuantity: Codable, Equatable, Sendable {
    public let value: DecimalAmount
    public let unit: String

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        value = try container.decode(DecimalAmount.self, forKey: .value)
        unit = try container.decode(String.self, forKey: .unit)
        guard !unit.isEmpty else { throw ContractError.invalid("empty unit") }
    }
}
