import Foundation
import LGTMCore
import Observation

/// What left the sidebar in the last two weeks, newest first, as the History window lists it.
@MainActor
@Observable
final class HistoryLog {
    private(set) var entries: [HistoryEntry] = []
    @ObservationIgnored private let db: Database
    @ObservationIgnored private var loaded = false

    init(db: Database = .shared) {
        self.db = db
    }

    func reload() {
        loaded = true
        entries = (try? HistoryRecords.all(in: db)) ?? []
    }

    func record(_ new: [HistoryEntry]) {
        guard !new.isEmpty else { return }
        do {
            try HistoryRecords.record(new, in: db)
        } catch {
            NSLog("LGTM: couldn't save the history: \(error)")
        }
        if loaded { reload() }
    }

    func remove(_ ids: Set<HistoryEntry.ID>) {
        try? HistoryRecords.delete(Array(ids), in: db)
        reload()
    }

    func entries(_ ids: Set<HistoryEntry.ID>) -> [HistoryEntry] {
        entries.filter { ids.contains($0.id) }
    }
}

extension HistoryEntry {
    /// A thread marked done; one about a PR shares the PR's row.
    init(thread item: InboxItem, at date: Date = .now) {
        if let ref = item.pullRequestRef {
            self.init(
                id: ref.key, kind: .pullRequest, title: item.title, repo: item.repo, number: item.number, url: item.url,
                threadId: item.id, doneAt: date)
        } else {
            self.init(
                id: Self.threadKey(item.id), kind: Kind(item.kind), title: item.title, repo: item.repo, number: item.number,
                url: item.url, threadId: item.id, doneAt: date)
        }
    }

    /// A PR that left the open list, merged or closed.
    init(pullRequest pr: RemotePR, at date: Date = .now) {
        self.init(
            id: pr.id, kind: .pullRequest, title: pr.title, repo: pr.repo, number: pr.number, url: pr.url, branch: pr.headRef,
            doneAt: date)
    }

    /// A trial discarded, or whose branch went, without becoming a PR.
    init(trial: LocalTrial, at date: Date = .now) {
        self.init(
            id: Self.trialKey(trial.id), kind: .trial, title: trial.title, repo: trial.draftPRRepo, number: trial.draftPRNumber,
            branch: trial.branch, worktreePath: trial.worktreePath, doneAt: date)
    }

    var location: String {
        switch (repo.map(GitHubRepo.shortName), number) {
        case (let repo?, let number?): "\(repo)#\(number)"
        case (let repo?, nil): repo
        default: branch ?? ""
        }
    }

    var glyph: Glyph {
        switch kind {
        case .pullRequest: Glyph(symbol: Octicon.gitPullRequest.symbol, color: .secondary)
        case .issue: Glyph(symbol: Octicon.issueOpened.symbol, color: .secondary)
        case .release: Glyph(symbol: Octicon.tag.symbol, color: .secondary)
        case .discussion: Glyph(symbol: Octicon.commentDiscussion.symbol, color: .secondary)
        case .commit: Glyph(symbol: Octicon.gitCommit.symbol, color: .secondary)
        case .checkSuite: Glyph(symbol: Octicon.workflow.symbol, color: .secondary)
        case .securityAlert: Glyph(symbol: Octicon.shield.symbol, color: .orange)
        case .other: Glyph(symbol: Octicon.bell.symbol, color: .secondary)
        case .trial: .trial
        }
    }

    /// Where Open in LGTM goes: a PR opens as a review, even merged.
    var reviewTarget: ReviewTarget? { pullRequest.map(ReviewTarget.pullRequest) }

    /// The trial's worktree, when it is still on disk.
    var existingWorktree: URL? {
        guard kind == .trial, let worktreePath, FileManager.default.fileExists(atPath: worktreePath) else { return nil }
        return URL(fileURLWithPath: worktreePath)
    }
}

extension HistoryEntry.Kind {
    init(_ kind: InboxSubjectKind) {
        switch kind {
        case .pullRequest: self = .pullRequest
        case .issue: self = .issue
        case .release: self = .release
        case .discussion: self = .discussion
        case .commit: self = .commit
        case .checkSuite: self = .checkSuite
        case .securityAlert: self = .securityAlert
        case .other: self = .other
        }
    }
}

/// History entries by the day they left, newest day first: "Today", "Yesterday", then "Monday, December 14".
struct HistoryDay: Identifiable, Equatable {
    var day: Date
    var title: String
    var entries: [HistoryEntry]

    var id: Date { day }

    static func group(_ entries: [HistoryEntry], now: Date, calendar: Calendar = .current) -> [HistoryDay] {
        var days: [HistoryDay] = []
        for entry in entries.sorted(by: { $0.doneAt > $1.doneAt }) {
            let day = calendar.startOfDay(for: entry.doneAt)
            if days.last?.day == day {
                days[days.count - 1].entries.append(entry)
            } else {
                days.append(HistoryDay(day: day, title: title(of: day, now: now, calendar: calendar), entries: [entry]))
            }
        }
        return days
    }

    static func title(of day: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        var style = Date.FormatStyle.dateTime.weekday(.wide).month(.wide).day()
        style.timeZone = calendar.timeZone
        return day.formatted(style)
    }
}
