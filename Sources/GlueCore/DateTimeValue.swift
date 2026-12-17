import Foundation

/// A native date picker (AXDateTimeArea). Its value is a date, not text or a number: System Settings'
/// Night Shift "From"/"to" fields hold 0001-01-02 05:52:58 UTC for 10:00 PM in Los Angeles, and glue
/// listed only the stepper inside, as value="0.5".
package enum DateTimeValue {
    package static let role = "AXDateTimeArea"
    package static let componentsAttribute = "AXDateTimeComponents"

    // NSDatePicker.ElementFlags, as AXDateTimeComponents reports them.
    private static let hourMinute = 0x000c, second = 0x0002, yearMonthDay = 0x00e0

    package struct Parts: Equatable {
        var date: Bool
        var time: Bool
        var seconds: Bool
    }

    /// Which parts the picker shows. Without AXDateTimeComponents, a date in year 1 is a time of day.
    package static func parts(components: Int?, date: Date, calendar: Calendar = .current) -> Parts {
        if let components, components != 0 {
            return Parts(date: components & yearMonthDay != 0, time: components & hourMinute != 0,
                         seconds: components & second != 0)
        }
        let timeOnly = calendar.component(.year, from: date) <= 1
        return Parts(date: !timeOnly, time: true, seconds: false)
    }

    /// The value as the picker draws it: "10:00 PM", "10/1/2026", or both. Finder's search date reads
    /// "10/ 1/2026", numbers with a four-digit year, not "Oct 1, 2026".
    package static func shown(_ date: Date, parts: Parts, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate((parts.date ? "yMd" : "") + (parts.time ? (parts.seconds ? "jmmss" : "jmm") : ""))
        // The formatter puts a narrow no-break space before PM; an agent copies a plain one.
        return formatter.string(from: date).replacingOccurrences(of: "\u{202F}", with: " ")
    }

    /// `current` with the parts written in `text` replaced: "22:30", "10:30 PM", "22:30:15", "2026-10-14",
    /// the date as glue shows it ("10/5/2026"), or a date and a time. Parts the text leaves out keep their
    /// current value, so a time-only picker keeps its (year 1) day.
    package static func parse(_ text: String, replacing current: Date, calendar: Calendar = .current, locale: Locale = .current) -> Date? {
        var words = text.trimmingCharacters(in: .whitespaces)
        var components = calendar.dateComponents([.era, .year, .month, .day, .hour, .minute, .second], from: current)
        if let match = words.firstMatch(of: #/(?:^|[ ,T]+)(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([AaPp]\.?[Mm]\.?)?$/#) {
            guard var hour = Int(match.1), let minute = Int(match.2), minute < 60 else { return nil }
            let second = match.3.flatMap { Int($0) } ?? 0
            guard second < 60 else { return nil }
            if let meridiem = match.4?.lowercased() {
                guard (1...12).contains(hour) else { return nil }
                hour = hour % 12 + (meridiem.hasPrefix("p") ? 12 : 0)
            } else if hour > 23 { return nil }
            components.hour = hour; components.minute = minute; components.second = second
            words = String(words[..<match.range.lowerBound])
        }
        if !words.isEmpty {
            guard let (year, month, day) = isoDate(words) ?? shownDate(words, calendar: calendar, locale: locale) else { return nil }
            components.era = 1
            components.year = year; components.month = month; components.day = day
        }
        guard let date = calendar.date(from: components) else { return nil }
        // Calendar rolls Feb 30 into March; that is not what was asked for.
        if let day = components.day, calendar.component(.day, from: date) != day { return nil }
        return date
    }

    /// Why `date` is outside the picker's AXMinValue…AXMaxValue, or nil. NSDatePicker clamps a write
    /// past its bounds: a fixture limited to October took 11/15/2026 and read 10/31/2026, and glue called
    /// that a stale read. A bound is compared as drawn, so a date-only picker whose bound
    /// carries a time of day still takes that day.
    package static func outOfRange(_ date: Date, min: Date?, max: Date?, parts: Parts,
                           timeZone: TimeZone = .current, locale: Locale = .current) -> String? {
        func drawn(_ d: Date) -> String { shown(d, parts: parts, timeZone: timeZone, locale: locale) }
        let allowed = [min.map { "from \(drawn($0))" }, max.map { "to \(drawn($0))" }].compactMap { $0 }.joined(separator: " ")
        if let min, date < min, drawn(date) != drawn(min) { return "\(drawn(date)) is before the earliest date it allows (\(allowed))" }
        if let max, date > max, drawn(date) != drawn(max) { return "\(drawn(date)) is after the latest date it allows (\(allowed))" }
        return nil
    }

    private static func isoDate(_ text: String) -> (Int, Int, Int)? {
        guard let match = text.wholeMatch(of: #/(\d{4})-(\d{1,2})-(\d{1,2})/#),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        return (year, month, day)
    }

    /// A date written the way `shown` writes it; Finder pads it as "10/ 1/2026".
    private static func shownDate(_ text: String, calendar: Calendar, locale: Locale) -> (Int, Int, Int)? {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = calendar.timeZone
        formatter.calendar = calendar
        formatter.setLocalizedDateFormatFromTemplate("yMd")
        let unpadded = text.replacingOccurrences(of: #"(?<=[/.-])\s+"#, with: "", options: .regularExpression)
        guard let date = formatter.date(from: text) ?? formatter.date(from: unpadded) else { return nil }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return (parts.year!, parts.month!, parts.day!)
    }
}

import ApplicationServices

extension DateTimeValue {
    /// The picker's value as drawn, or nil when it holds no date.
    package static func shown(value: Any?, components: Any?) -> String? {
        guard let date = value as? Date else { return nil }
        return shown(date, parts: parts(components: (components as? NSNumber)?.intValue, date: date))
    }

    package static func shown(_ element: AXUIElement) -> String? {
        shown(value: TargetWindow.attribute(element, kAXValueAttribute), components: TargetWindow.attribute(element, componentsAttribute))
    }

    package static func parts(_ element: AXUIElement, date: Date) -> Parts {
        parts(components: (TargetWindow.attribute(element, componentsAttribute) as? NSNumber)?.intValue, date: date)
    }
}
