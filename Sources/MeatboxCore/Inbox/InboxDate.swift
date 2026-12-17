import Foundation

public enum InboxDate {
    case detail

    public func string(
        _ date: Date, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        let style = Date.FormatStyle(
            locale: locale,
            calendar: calendar,
            timeZone: calendar.timeZone
        )
        let time = date.formatted(style.hour().minute())
        let day = style.month(.abbreviated).day()
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        let stamp = date.formatted(sameYear ? day : day.year())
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
