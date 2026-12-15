import MeatboxCore
import SwiftUI

extension Timestamp {
    var instant: Date {
        Date(timeIntervalSince1970: Double(unixSeconds) + Double(nanoseconds) / 1_000_000_000)
    }

    var local: String {
        instant.inboxTimestamp
    }
}

extension MoneyAmount {
    var display: String {
        "\(currency.stringValue) \(amount.stringValue)"
    }
}
