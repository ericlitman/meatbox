import Foundation

public enum InboxDate {
    case row, detail

    public func string(
        _ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        let style = Date.FormatStyle(
            locale: locale,
            calendar: calendar,
            timeZone: calendar.timeZone
        )
        let time = date.formatted(style.hour().minute())
        if self == .row {
            if calendar.isDate(date, inSameDayAs: now) {
                return "Today, \(time)"
            }
            let previous = calendar.date(byAdding: .day, value: -1, to: now)
            if let previous, calendar.isDate(date, inSameDayAs: previous) {
                return "Yesterday, \(time)"
            }
        }
        let day = style.month(.abbreviated).day()
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        let stamp = date.formatted(sameYear ? day : day.year())
        if self == .row {
            return sameYear ? "\(stamp), \(time)" : stamp
        }
        return "\(stamp) at \(time)"
    }
}

public extension Date {
    var inboxTimestamp: String {
        InboxDate.detail.string(self)
    }
}

public extension URL {
    var serverHost: String {
        let trail = path(percentEncoded: false).trimmingCharacters(in: ["/"])
        return (host() ?? "") + (port.map { ":\($0)" } ?? "") + (trail.isEmpty ? "" : "/\(trail)")
    }

    var serverAddress: String {
        (scheme.map { "\($0)://" } ?? "") + serverHost
    }
}
