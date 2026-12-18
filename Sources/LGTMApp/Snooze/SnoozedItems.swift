import Foundation
import LGTMCore

extension SnoozeRecord {
    init(wake: SnoozeWake, note: String?, at date: Date, pr: RemotePR?) {
        self.init(wake: wake, note: note, at: date)
        markSeen(pr)
    }

    /// A review, comment or push moves `updatedAt`; CI failing doesn't, so it is tracked on its own.
    func hasActivity(_ pr: RemotePR) -> Bool {
        if let seenUpdatedAt, pr.updatedAt > seenUpdatedAt { return true }
        return pr.checksFailed && seenChecksFailed == false
    }

    mutating func markSeen(_ pr: RemotePR?) {
        guard let pr else { return }
        seenUpdatedAt = pr.updatedAt
        seenChecksFailed = pr.checksFailed
    }
}

enum SnoozedItems {
    static func load(in db: Database = .shared) -> [String: SnoozeRecord] {
        (try? SnoozeRecords.all(in: db)) ?? [:]
    }

    /// Writes the changed keys only (nil deletes), so a snooze the CLI just wrote survives.
    static func save(_ changes: [String: SnoozeRecord?], in db: Database = .shared) {
        do {
            try SnoozeRecords.save(changes, in: db)
        } catch {
            NSLog("LGTM: couldn't save the snoozes: \(error)")
        }
    }

    static func dueKeys(
        _ records: [String: SnoozeRecord], at now: Date, closedBlockers: Set<PullRequestRef> = [], liveTrials: Set<TrialID>? = nil
    ) -> [String] {
        records.filter { $0.value.isDue(at: now, closedBlockers: closedBlockers, liveTrials: liveTrials) }.map(\.key).sorted()
    }

    /// The soonest timed wake still ahead.
    static func nextWake(_ records: [String: SnoozeRecord]) -> Date? {
        records.values.filter(\.isActive).compactMap(\.until).min()
    }

    /// Drops PRs that are no longer open, and trials that are gone when `trials` is known.
    static func pruned(_ records: [String: SnoozeRecord], openPRs: Set<String>?, trials: Set<TrialID>?) -> [String: SnoozeRecord] {
        records.filter { key, _ in
            switch ReviewTarget(snoozeKey: key) {
            case .pullRequest?: openPRs?.contains(key) ?? true
            case .trial(let id)?: trials?.contains(id) ?? true
            case nil: false
            }
        }
    }
}

extension ReviewTarget {
    /// `PullRequestRef.key` for a PR, as `RemotePR.id`; the trial id for a trial.
    var snoozeKey: String {
        switch self {
        case .trial(let id): id
        case .pullRequest(let ref): ref.key
        }
    }

    init?(snoozeKey key: String) {
        if let ref = PullRequestRef.parse(key) {
            self = .pullRequest(ref)
        } else if !key.isEmpty, !key.contains("#") {
            self = .trial(key)
        } else {
            return nil
        }
    }
}


/// The snooze choices offered everywhere, computed in `calendar`'s time zone.
enum SnoozePreset: CaseIterable, Identifiable {
    case laterToday, tomorrow, monday, nextWeek

    var id: Self { self }

    var title: String {
        switch self {
        case .laterToday: "Later Today"
        case .tomorrow: "Tomorrow"
        case .monday: "Monday"
        case .nextWeek: "Next Week"
        }
    }

    /// Late in the evening, three hours from now is no longer today.
    func title(from now: Date, calendar: Calendar = .current) -> String {
        guard self == .laterToday, !calendar.isDate(date(from: now, calendar: calendar), inSameDayAs: now) else { return title }
        return "In 3 Hours"
    }

    /// Morning presets wake at 9 AM local time, whatever the UTC offset that day.
    func date(from now: Date, calendar: Calendar = .current) -> Date {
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

/// Short wake times for rows and menus: "3:42 PM" today, "tomorrow 9 AM", "Mon 9 AM" this week, then "Dec 18".
enum SnoozeFormat {
    static func time(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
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
    static func detail(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let clock = calendar.component(.minute, from: date) != 0 ? "jmm" : "j"
        if calendar.isDate(date, inSameDayAs: now) { return format(date, clock, calendar) }
        let today = calendar.startOfDay(for: now)
        if let week = calendar.date(byAdding: .day, value: 7, to: today), date < week {
            return format(date, "EEE\(clock)", calendar)
        }
        return format(date, "EEEMMMd\(clock)", calendar)
    }

    static func wakeLabel(_ record: SnoozeRecord, now: Date, calendar: Calendar = .current) -> String {
        switch record.blockers.count {
        case 0: break
        case 1: return "until \(record.blockers[0].label) merges"
        case 2: return "until \(record.blockers[0].label) and \(record.blockers[1].label) merge"
        default: return "until \(record.blockers.count) PRs merge"
        }
        if let trial = record.blockerTrial { return "until \(trial) merges" }
        guard let until = record.until else { return "snoozed" }
        return "until \(time(until, now: now, calendar: calendar))"
    }

    /// "Snoozed until infra#1 and web#2 merge", every blocking PR named and linked, unlike the row's short label.
    static func headerParts(_ record: SnoozeRecord, now: Date) -> [DiffHeader.Item.Part] {
        let blockers = record.blockers
        guard !blockers.isEmpty else { return [.init(text: "Snoozed \(wakeLabel(record, now: now))")] }
        var parts: [DiffHeader.Item.Part] = [.init(text: "Snoozed until ")]
        for (index, blocker) in blockers.enumerated() {
            if index > 0 { parts.append(.init(text: index == blockers.count - 1 ? " and " : ", ")) }
            parts.append(.init(text: blocker.label, url: "https://github.com/\(blocker.repo)/pull/\(blocker.number)"))
        }
        parts.append(.init(text: blockers.count == 1 ? " merges" : " merge"))
        return parts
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
