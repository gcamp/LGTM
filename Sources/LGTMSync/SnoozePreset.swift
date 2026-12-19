import Foundation

/// The snooze choices offered everywhere, computed in `calendar`'s time zone.
public enum SnoozePreset: CaseIterable, Identifiable, Sendable {
    case laterToday, tomorrow, monday, nextWeek

    public var id: Self { self }

    public var title: String {
        switch self {
        case .laterToday: "Later Today"
        case .tomorrow: "Tomorrow"
        case .monday: "Monday"
        case .nextWeek: "Next Week"
        }
    }

    /// Late in the evening, three hours from now is no longer today.
    public func title(from now: Date, calendar: Calendar = .current) -> String {
        guard self == .laterToday, !calendar.isDate(date(from: now, calendar: calendar), inSameDayAs: now) else { return title }
        return "In 3 Hours"
    }

    /// Morning presets wake at 9 AM local time, whatever the UTC offset that day.
    public func date(from now: Date, calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        switch self {
        case .laterToday:
            return now.addingTimeInterval(3 * 3600)
        case .tomorrow:
            return Self.nineAM(daysAfter: 1, today, calendar: calendar)
        case .monday:
            let weekday = calendar.component(.weekday, from: now)
            let days = (9 - weekday) % 7
            return Self.nineAM(daysAfter: days == 0 ? 7 : days, today, calendar: calendar)
        case .nextWeek:
            return calendar.date(byAdding: .day, value: 7, to: now) ?? now.addingTimeInterval(7 * 86400)
        }
    }

    private static func nineAM(daysAfter days: Int, _ today: Date, calendar: Calendar) -> Date {
        let day = calendar.date(byAdding: .day, value: days, to: today) ?? today
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
    }
}
