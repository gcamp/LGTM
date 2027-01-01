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

    /// Drops PRs that are no longer open, and trials that are gone when `trials` is known. A project's goes with its record.
    static func pruned(_ records: [String: SnoozeRecord], openPRs: Set<String>?, trials: Set<TrialID>?) -> [String: SnoozeRecord] {
        records.filter { key, _ in
            switch SnoozeSubject(key: key) {
            case .review(.pullRequest)?: openPRs?.contains(key) ?? true
            case .review(.trial(let id))?: trials?.contains(id) ?? true
            case .project?: true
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
        } else if !key.isEmpty, !key.contains("#"), !key.hasPrefix(SnoozeRecords.projectPrefix) {
            self = .trial(key)
        } else {
            return nil
        }
    }
}


/// What a snooze holds back: one review, or a project with every review in it, those that join it meanwhile included.
enum SnoozeSubject: Hashable {
    case review(ReviewTarget)
    case project(ProjectID)

    /// Its row in `snoozes`.
    var key: String {
        switch self {
        case .review(let target): target.snoozeKey
        case .project(let id): SnoozeRecords.projectKey(id)
        }
    }

    init?(key: String) {
        if key.hasPrefix(SnoozeRecords.projectPrefix) {
            self = .project(String(key.dropFirst(SnoozeRecords.projectPrefix.count)))
        } else if let target = ReviewTarget(snoozeKey: key) {
            self = .review(target)
        } else {
            return nil
        }
    }
}

extension SnoozeFormat {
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
}
