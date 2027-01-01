import Foundation

/// Short wake times for rows and menus: "3:42 PM" today, "tomorrow 9 AM", "Mon 9 AM" this week, then "Dec 18".
public enum SnoozeFormat {
    public static func time(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let today = calendar.startOfDay(for: now)
        let minutes = calendar.component(.minute, from: date) != 0
        let clock = minutes ? "jmm" : "j"
        if calendar.isDate(date, inSameDayAs: now) { return format(date, clock, calendar) }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: today), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow \(format(date, clock, calendar))"
        }
        if let week = calendar.date(byAdding: .day, value: 7, to: today), date > now, date < week {
            return format(date, "EEE\(clock)", calendar)
        }
        return format(date, calendar.isDate(date, equalTo: now, toGranularity: .year) ? "MMMd" : "yMMMd", calendar)
    }

    /// Absolute times for the presets: "3:42 PM" today, "Sat 9 AM" this week, then "Fri, Dec 18, 2:30 PM".
    public static func detail(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let clock = calendar.component(.minute, from: date) != 0 ? "jmm" : "j"
        if calendar.isDate(date, inSameDayAs: now) { return format(date, clock, calendar) }
        let today = calendar.startOfDay(for: now)
        if let week = calendar.date(byAdding: .day, value: 7, to: today), date < week {
            return format(date, "EEE\(clock)", calendar)
        }
        return format(date, "EEEMMMd\(clock)", calendar)
    }

    /// The labels around the time are English, so the time is too, in the region's style.
    private static func englishLocale(_ locale: Locale) -> Locale {
        locale.language.languageCode == .english ? locale : Locale(languageCode: .english, languageRegion: locale.region)
    }

    private static func format(_ date: Date, _ template: String, _ calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = englishLocale(calendar.locale ?? .current)
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }
}
