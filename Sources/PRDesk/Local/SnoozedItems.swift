import Foundation

/// A GitHub PR named by repo and number, e.g. the one a snooze waits on.
struct PullRequestRef: Codable, Hashable, Sendable {
    var repo: String    // "owner/name"
    var number: Int

    var label: String { "\(repo.split(separator: "/").last.map(String.init) ?? repo)#\(number)" }

    /// Accepts `owner/repo#n`, `repo#n` or `#n` resolved against `defaultRepo`'s owner and repo, or a GitHub PR URL.
    static func parse(_ text: String, defaultRepo: String?) -> PullRequestRef? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), let host = url.host(), host.lowercased().hasSuffix("github.com") {
            let parts = url.path().split(separator: "/").map(String.init)
            guard parts.count >= 4, ["pull", "pulls"].contains(parts[2]), let number = Int(parts[3]) else { return nil }
            return make(owner: parts[0], name: parts[1], number: number)
        }
        let halves = text.split(separator: "#", omittingEmptySubsequences: false).map(String.init)
        guard halves.count == 2, let number = Int(halves[1]) else { return nil }
        let defaults = defaultRepo?.split(separator: "/").map(String.init) ?? []
        let path = halves[0].split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        switch path.count {
        case 1 where path[0].isEmpty && defaults.count == 2: return make(owner: defaults[0], name: defaults[1], number: number)
        case 1 where defaults.count == 2: return make(owner: defaults[0], name: path[0], number: number)
        case 2: return make(owner: path[0], name: path[1], number: number)
        default: return nil
        }
    }

    /// Names go into a GraphQL request, so only GitHub's own owner and repo characters pass.
    private static func make(owner: String, name: String, number: Int) -> PullRequestRef? {
        guard isName(owner), isName(name), number > 0 else { return nil }
        return PullRequestRef(repo: "\(owner)/\(name)", number: number)
    }

    private static func isName(_ part: String) -> Bool {
        !part.isEmpty && part.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0)) }
    }
}

/// When a snoozed item comes back: at a date, or once another PR merges or closes.
enum SnoozeWake: Hashable {
    case until(Date)
    case merged(PullRequestRef)
}

/// A snoozed PR or trial, a row of `snoozes`. `wokeAt` keeps the "Back from snooze" dot until it's seen.
struct SnoozeRecord: Hashable {
    var until: Date?
    var blocker: PullRequestRef?
    var note: String?
    var snoozedAt: Date
    var seenUpdatedAt: Date?        // the PR's updatedAt when last looked at, for the activity dot
    var seenChecksFailed: Bool?
    var wokeAt: Date?

    init(wake: SnoozeWake, note: String?, at date: Date, pr: RemotePR?) {
        switch wake {
        case .until(let until): self.until = until
        case .merged(let blocker): self.blocker = blocker
        }
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = note?.isEmpty == false ? note : nil
        snoozedAt = date
        seenUpdatedAt = pr?.updatedAt
        seenChecksFailed = pr?.checksFailed
    }

    var isActive: Bool { wokeAt == nil }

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

    func isDue(at now: Date, closedBlockers: Set<PullRequestRef>) -> Bool {
        guard isActive else { return false }
        if let until, until <= now { return true }
        if let blocker, closedBlockers.contains(blocker) { return true }
        return false
    }
}

enum SnoozedItems {
    static func load(in db: Database = .shared) -> [String: SnoozeRecord] {
        var records: [String: SnoozeRecord] = [:]
        for row in (try? db.query("SELECT * FROM snoozes")) ?? [] {
            guard let key = row.string("item_key"), let snoozedAt = row.date("snoozed_at") else { continue }
            var record = SnoozeRecord(wake: .until(.distantFuture), note: row.string("note"), at: snoozedAt, pr: nil)
            record.until = row.date("wake_at")
            if let repo = row.string("blocker_repo"), let number = row.int("blocker_number") {
                record.blocker = PullRequestRef(repo: repo, number: number)
            }
            record.seenUpdatedAt = row.date("seen_updated_at")
            record.seenChecksFailed = row.bool("seen_checks_failed")
            record.wokeAt = row.date("woke_at")
            records[key] = record
        }
        return records
    }

    static func save(_ records: [String: SnoozeRecord], in db: Database = .shared) {
        do {
            try db.transaction {
                try db.execute("DELETE FROM snoozes")
                for (key, record) in records {
                    try db.execute(
                        """
                        INSERT INTO snoozes (item_key, wake_at, blocker_repo, blocker_number, note, snoozed_at, seen_updated_at,
                            seen_checks_failed, woke_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        key, record.until, record.blocker?.repo, record.blocker?.number, record.note, record.snoozedAt,
                        record.seenUpdatedAt, record.seenChecksFailed, record.wokeAt)
                }
            }
        } catch {
            NSLog("LGTM: couldn't save the snoozes: \(error)")
        }
    }

    static func dueKeys(_ records: [String: SnoozeRecord], at now: Date, closedBlockers: Set<PullRequestRef> = []) -> [String] {
        records.filter { $0.value.isDue(at: now, closedBlockers: closedBlockers) }.map(\.key).sorted()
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
    /// "owner/name#n" for a PR, as `RemotePR.id`; the trial id for a trial.
    var snoozeKey: String {
        switch self {
        case .trial(let id): id
        case .pullRequest(let repo, let number): "\(repo)#\(number)"
        }
    }

    init?(snoozeKey key: String) {
        let halves = key.split(separator: "#")
        if halves.count == 2, halves[0].split(separator: "/").count == 2, let number = Int(halves[1]) {
            self = .pullRequest(repo: String(halves[0]), number: number)
        } else if !key.isEmpty, !key.contains("#") {
            self = .trial(key)
        } else {
            return nil
        }
    }
}

extension RemotePR {
    var target: ReviewTarget { .pullRequest(repo: repo, number: number) }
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
        if let blocker = record.blocker { return "until \(blocker.label) merges" }
        guard let until = record.until else { return "snoozed" }
        return "until \(time(until, now: now, calendar: calendar))"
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
