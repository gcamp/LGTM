import Foundation
import Testing
@testable import LGTMApp

struct InboxFoldingTests {
    @Test func threadsOnAListedPRMoveToItsRow() {
        let listed = pr(.awaitingReview, number: 1)
        let trial = LocalTrial(
            id: "t", repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main", title: "T", body: "",
            draftPRNumber: 2, draftPRRepo: "O/R", createdAt: .now)
        let sidebar = SidebarGrouping(groups: [group("a", [.pullRequest(listed)])], loose: [.trial(trial)])
        let onListed = thread("1", number: 1)
        let onMirrored = thread("2", number: 2)
        let issue = thread("3", number: 1, kind: .issue)
        let elsewhere = thread("4", number: 9)
        let folding = InboxFolding(inbox: [onListed, onMirrored, issue, elsewhere], sidebar: sidebar)
        #expect(folding.unfolded.map(\.id) == ["3", "4"])
        #expect(folding.byRow[listed.target] == [onListed])
        #expect(folding.byRow[.trial("t")] == [onMirrored])
        #expect(folding.row(of: "2") == .trial("t") && folding.row(of: "3") == nil)
    }

    @Test func onlyUnreadThreadsMarkTheirRow() {
        let first = pr(.awaitingReview, number: 1)
        let second = pr(.awaitingReview, number: 2)
        var read = thread("2", number: 2)
        read.unread = false
        let folding = InboxFolding(
            inbox: [thread("1", number: 1), read], sidebar: SidebarGrouping(loose: [.pullRequest(first), .pullRequest(second)]))
        #expect(folding.unreadRows == [first.target])
    }

    @MainActor @Test func badgeCountsANotifiedRowOnce() throws {
        let store = AppStore(db: try TestDatabase.make())
        store.remotePRs = [pr(.awaitingReview, number: 1), pr(.ciFailing, number: 2)]
        store.inbox = [thread("1", number: 1), thread("2", number: 1), thread("3", number: 2), thread("4", number: 9)]
        #expect(store.inboxList.map(\.id) == ["4"])
        #expect(store.attentionCount(countingInbox: false) == 1)
        // The failing PR already counts; the awaiting one counts once for both its threads; #9 counts in the Inbox.
        #expect(store.attentionCount(countingInbox: true) == 3)
    }

    @MainActor @Test func reportsPRsThatLeaveTheList() throws {
        let store = AppStore(db: try TestDatabase.make())
        var closed: [Set<String>] = []
        store.onPullRequestsClosed = { closed.append($0) }
        store.remotePRs = [pr(.awaitingReview, number: 1), pr(.ciFailing, number: 2)]
        store.remotePRs = [pr(.readyToMerge, number: 2)]
        #expect(closed == [["o/r#1"]])
    }

    @Test func notifiedRowsSkipTheFilterAndTheTail() {
        let awaiting = ProjectItem.pullRequest(pr(.awaitingReview, number: 1))
        let other = ProjectItem.pullRequest(pr(.awaitingReview, number: 2))
        let sidebar = SidebarGrouping(loose: [awaiting, other])
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [awaiting.target: [.awaitingReview], other.target: [.awaitingReview]]
        let plain = SidebarLayout(
            sidebar, statuses: statuses, needsUser: [], filter: SidebarFilter(), selection: [], collapsed: [], expandedTails: [],
            notified: [awaiting.target])
        #expect(plain.loose?.tail.actionable == [awaiting] && plain.loose?.tail.waiting == [other])
        let needsMe = SidebarLayout(
            sidebar, statuses: statuses, needsUser: [], filter: SidebarFilter(statuses: SidebarStatus.needsMe), selection: [],
            collapsed: [], expandedTails: [], notified: [awaiting.target])
        #expect(needsMe.reviewOrder(selection: []) == [awaiting.target])
    }

    private func thread(_ id: String, number: Int, kind: InboxSubjectKind = .pullRequest) -> InboxItem {
        InboxItem(
            id: id, reason: "author", kind: kind, title: "T\(id)", repo: "o/r", number: number,
            url: URL(string: "https://github.com/o/r/pull/\(number)")!, updatedAt: .now, unread: true)
    }

    private func pr(_ section: PRSection, number: Int) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b", isDraft: section == .draft, section: section, updatedAt: .now)
    }

    private func group(_ id: String, _ items: [ProjectItem]) -> ProjectGroup {
        ProjectGroup(project: Project(id: id, name: id, createdAt: .now), items: items)
    }
}
