import Foundation

/// A GitHub PR named by repo and number. GitHub names are case-insensitive, so equality and hashing go by `key`.
public struct PullRequestRef: Codable, Hashable, Sendable, CustomStringConvertible {
    public var repo: String    // "owner/name" in GitHub's casing, for display and API calls
    public var number: Int

    public init(repo: String, number: Int) {
        self.repo = repo
        self.number = number
    }

    /// "owner/name#n", lowercased: how the database and every lookup name a PR.
    public var key: String { "\(repo.lowercased())#\(number)" }

    /// "owner/name#n" in GitHub's casing.
    public var description: String { "\(repo)#\(number)" }

    public var label: String { "\(repo.split(separator: "/").last.map(String.init) ?? repo)#\(number)" }

    public static func == (lhs: PullRequestRef, rhs: PullRequestRef) -> Bool {
        lhs.number == rhs.number && lhs.repo.lowercased() == rhs.repo.lowercased()
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(key)
    }

    /// Accepts `owner/repo#n` (any casing, so also a `key`), a GitHub PR URL, or `repo#n` or `#n` resolved against
    /// `defaultRepo`'s owner and repo.
    public static func parse(_ text: String, defaultRepo: String? = nil) -> PullRequestRef? {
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

    /// Several references separated by commas or whitespace; nil when there are none or one doesn't parse.
    public static func parseList(_ text: String, defaultRepo: String? = nil) -> [PullRequestRef]? {
        let parts = text.split { $0 == "," || $0.isWhitespace }.map(String.init)
        var refs: [PullRequestRef] = []
        for part in parts {
            guard let ref = parse(part, defaultRepo: defaultRepo) else { return nil }
            if !refs.contains(ref) { refs.append(ref) }
        }
        return refs.isEmpty ? nil : refs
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

/// When a snoozed item comes back: at a date, once other PRs have all merged or closed, or once a trial's PR does.
public enum SnoozeWake: Hashable, Sendable {
    case until(Date)
    case merged([PullRequestRef])
    /// Becomes `.merged` when the trial is published from LGTM; wakes if the trial goes away unpublished.
    case trialMerged(TrialID)
}

/// A snoozed PR, trial or project, a row of `snoozes`. `wokeAt` keeps the "Back from snooze" dot until it's seen.
public struct SnoozeRecord: Codable, Hashable, Sendable {
    public var until: Date?
    public var blockers: [PullRequestRef] = []
    public var blockerTrial: TrialID?
    public var note: String?
    public var snoozedAt: Date
    public var seenUpdatedAt: Date?        // the PR's updatedAt when last looked at, for the activity dot
    public var seenChecksFailed: Bool?
    public var wokeAt: Date?

    public init(wake: SnoozeWake, note: String?, at date: Date) {
        switch wake {
        case .until(let until): self.until = until
        case .merged(let blockers): self.blockers = blockers
        case .trialMerged(let trial): blockerTrial = trial
        }
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = note?.isEmpty == false ? note : nil
        snoozedAt = date
    }

    public var isActive: Bool { wokeAt == nil }

    /// Whether it only waits for reviews among `keys`, trial ids and `PullRequestRef.key`s, to merge.
    public func waitsOnly(on keys: Set<String>) -> Bool {
        let waits = blockers.map(\.key) + [blockerTrial].compactMap(\.self)
        return isActive && until == nil && !waits.isEmpty && waits.allSatisfy(keys.contains)
    }

    /// `liveTrials` is nil until the trials have been read, so a trial blocker never wakes on a guess.
    public func isDue(at now: Date, closedBlockers: Set<PullRequestRef>, liveTrials: Set<TrialID>? = nil) -> Bool {
        guard isActive else { return false }
        if let until, until <= now { return true }
        if !blockers.isEmpty, blockers.allSatisfy(closedBlockers.contains) { return true }
        if let blockerTrial, let liveTrials, !liveTrials.contains(blockerTrial) { return true }
        return false
    }
}

/// The `snoozes` table, keyed by `PullRequestRef.key` for a PR, the trial id or `projectKey`. Writes touch only their own rows, so the app
/// and the CLI never drop each other's snoozes.
public enum SnoozeRecords {
    /// No trial id starts with it: git allows no ":" in a branch name.
    public static let projectPrefix = "project:"

    public static func projectKey(_ id: ProjectID) -> String { projectPrefix + id }

    public static func all(in db: Database = .shared) throws -> [String: SnoozeRecord] {
        var records: [String: SnoozeRecord] = [:]
        for row in try db.query("SELECT * FROM snoozes") {
            guard let key = row.string("item_key"), let record = record(row) else { continue }
            records[key] = record
        }
        return records
    }

    public static func record(_ key: String, in db: Database = .shared) throws -> SnoozeRecord? {
        try db.query("SELECT * FROM snoozes WHERE item_key = ?", key).first.flatMap(record)
    }

    /// Writes each record, and deletes the keys mapped to nil, in one transaction.
    public static func save(_ changes: [String: SnoozeRecord?], in db: Database = .shared) throws {
        try db.transaction {
            for (key, record) in changes {
                guard let record else {
                    try db.execute("DELETE FROM snoozes WHERE item_key = ?", key)
                    continue
                }
                try db.execute(
                    """
                    INSERT OR REPLACE INTO snoozes (item_key, wake_at, blockers, blocker_trial, note,
                        snoozed_at, seen_updated_at, seen_checks_failed, woke_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    key, record.until, blockersColumn(record.blockers), record.blockerTrial, record.note,
                    record.snoozedAt, record.seenUpdatedAt, record.seenChecksFailed, record.wokeAt)
            }
        }
    }

    /// After a trial is published: snoozes waiting on it now wait on its PR. Returns how many it moved.
    @discardableResult
    public static func trialPublished(_ trial: TrialID, as pullRequest: PullRequestRef, in db: Database = .shared) throws -> Int {
        let moved = try db.transaction {
            let count = try db.query("SELECT COUNT(*) AS n FROM snoozes WHERE blocker_trial = ?", trial).first?.int("n") ?? 0
            try db.execute(
                "UPDATE snoozes SET blockers = ?, blocker_trial = NULL WHERE blocker_trial = ?",
                blockersColumn([pullRequest]), trial)
            return count
        }
        if moved > 0 { db.notifyChanged() }
        return moved
    }

    /// "Owner/Name#n" per line, GitHub's casing kept.
    private static func blockersColumn(_ blockers: [PullRequestRef]) -> String? {
        blockers.isEmpty ? nil : blockers.map(\.description).joined(separator: "\n")
    }

    private static func record(_ row: Row) -> SnoozeRecord? {
        guard let snoozedAt = row.date("snoozed_at") else { return nil }
        var record = SnoozeRecord(wake: .until(.distantFuture), note: row.string("note"), at: snoozedAt)
        record.until = row.date("wake_at")
        record.blockers = row.string("blockers").flatMap { PullRequestRef.parseList($0) } ?? []
        record.blockerTrial = row.string("blocker_trial")
        record.seenUpdatedAt = row.date("seen_updated_at")
        record.seenChecksFailed = row.bool("seen_checks_failed")
        record.wokeAt = row.date("woke_at")
        return record
    }
}
