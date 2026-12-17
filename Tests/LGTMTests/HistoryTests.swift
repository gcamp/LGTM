import Foundation
import Testing
@testable import LGTMApp
@testable import LGTMCore

struct HistoryTests {
    private let now = TestDatabase.date

    private func pr(_ number: Int, branch: String = "b") -> RemotePR {
        RemotePR(repo: "O/R", number: number, title: "PR \(number)", url: URL(string: "https://github.com/O/R/pull/\(number)")!,
                 headRef: branch, isDraft: false, section: .awaitingReview, updatedAt: now)
    }

    private func trial(_ id: String, branch: String) -> LocalTrial {
        LocalTrial(id: id, repoPath: "/r", worktreePath: "/r", branch: branch, baseRef: "origin/main", title: "Trial \(id)", body: "",
                   createdAt: now)
    }

    private func thread(_ id: String, kind: InboxSubjectKind, number: Int) -> InboxItem {
        InboxItem(id: id, reason: "mention", kind: kind, title: "Thread \(id)", repo: "O/R", number: number,
                  url: URL(string: "https://github.com/O/R/issues/\(number)")!, updatedAt: now, unread: true)
    }

    @Test func aThreadAndItsPullRequestShareOneRowThatKeepsTheThread() throws {
        let db = try TestDatabase.make()
        try HistoryRecords.record([HistoryEntry(thread: thread("9", kind: .pullRequest, number: 4), at: now)], in: db)
        try HistoryRecords.record([HistoryEntry(pullRequest: pr(4), at: now.addingTimeInterval(60))], in: db)
        let entries = try HistoryRecords.all(now: now, in: db)
        #expect(entries.count == 1)
        #expect(entries[0].id == "o/r#4" && entries[0].threadId == "9" && entries[0].branch == "b")
        #expect(entries[0].doneAt == now.addingTimeInterval(60) && entries[0].reviewTarget == .pullRequest(PullRequestRef(repo: "O/R", number: 4)))
    }

    @Test func keepsTwoWeeksNewestFirst() throws {
        let db = try TestDatabase.make()
        let old = HistoryEntry(thread: thread("1", kind: .issue, number: 1), at: now.addingTimeInterval(-15 * 86400))
        let recent = HistoryEntry(thread: thread("2", kind: .issue, number: 2), at: now.addingTimeInterval(-86400))
        try HistoryRecords.record([old], in: db)
        try HistoryRecords.record([recent, HistoryEntry(trial: trial("t", branch: "x"), at: now)], in: db)
        #expect(try HistoryRecords.all(now: now, in: db).map(\.id) == ["trial:t", "thread:2"])
        #expect(try db.query("SELECT item_key FROM history").count == 2)
        try HistoryRecords.delete(["trial:t"], in: db)
        #expect(try HistoryRecords.all(now: now, in: db).map(\.id) == ["thread:2"])
    }

    @MainActor @Test func recordsPullRequestsThatCloseAndTrialsThatLeaveUnpublished() throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        store.remotePRs = [pr(1), pr(2)]
        store.remotePRs = [pr(2)]
        store.localTrials = [trial("gone", branch: "gone"), trial("published", branch: "published")]
        // Publishing lists the trial's PR before the trial's row goes.
        store.remotePRs = [pr(2), pr(3, branch: "published")]
        store.localTrials = []
        #expect(Set(try HistoryRecords.all(in: db).map(\.id)) == ["o/r#1", "trial:gone"])
    }

    @Test func groupsByDayWithRelativeTitles() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Toronto")!
        let today = calendar.date(bySettingHour: 15, minute: 0, second: 0, of: now)!
        let entries = [0, -1, -3600, -86400, -3 * 86400].map { offset in
            HistoryEntry(id: "\(offset)", kind: .issue, title: "", doneAt: today.addingTimeInterval(TimeInterval(offset)))
        }
        let days = HistoryDay.group(entries.shuffled(), now: today, calendar: calendar)
        #expect(days.map(\.entries.count) == [3, 1, 1])
        #expect(days[0].title == "Today" && days[1].title == "Yesterday")
        #expect(days[0].entries.map(\.id) == ["0", "-1", "-3600"])
    }
}
