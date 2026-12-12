import Foundation
import Testing
@testable import PRDesk

struct SidebarFilterTests {
    @Test func statusesFollowTheItemKind() {
        let trial = ProjectItem.trial(LocalTrial(
            id: "t", repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main", title: "T", body: "",
            createdAt: .now))
        #expect(SidebarStatus.of(trial, review: .unreviewed, quickActionRunning: false) == [.notReviewed])
        #expect(SidebarStatus.of(trial, review: .waiting, quickActionRunning: true) == [.waitingOnClaude, .quickActionRunning])
        #expect(SidebarStatus.of(.pullRequest(pr(.draft)), review: .newCommits, quickActionRunning: false) == [.draft, .newCommits])
        #expect(SidebarStatus.of(.pullRequest(pr(.ciFailing)), review: .unreviewed, quickActionRunning: false) == [.ciFailing])
        var handled = pr(.changesRequested)
        handled.handled = true
        #expect(SidebarStatus.of(.pullRequest(handled), review: .unreviewed, quickActionRunning: false) == [.handled])
    }

    @Test func roundTripsThroughStorage() {
        let filter = SidebarFilter(statuses: SidebarStatus.needsMe)
        #expect(SidebarFilter(rawValue: filter.rawValue) == filter)
        #expect(filter.isNeedsMe && filter.summary == "Needs Me")
        #expect(SidebarFilter(rawValue: "draft,bogus").statuses == [.draft])
        #expect(SidebarFilter(rawValue: "").isActive == false)
    }

    @Test func hidesEmptyProjectsButKeepsTheSelection() {
        let failing = ProjectItem.pullRequest(pr(.ciFailing, number: 1))
        let waiting = ProjectItem.pullRequest(pr(.awaitingReview, number: 2))
        let other = ProjectItem.pullRequest(pr(.awaitingReview, number: 3))
        let sidebar = SidebarGrouping(
            groups: [group("a", [failing, waiting]), group("b", [other]), group("c", [])], loose: [other, failing])
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [failing.target: [.ciFailing], waiting.target: [.awaitingReview], other.target: [.awaitingReview]]
        let filter = SidebarFilter(statuses: SidebarStatus.needsMe)
        let plain = filter.apply(to: sidebar, statuses: statuses, keeping: [])
        #expect(plain.groups.map(\.id) == ["a"])
        #expect(plain.groups[0].items == [failing])
        #expect(plain.loose == [failing])
        let kept = filter.apply(to: sidebar, statuses: statuses, keeping: [.review(other.target), .project("c")])
        #expect(kept.groups.map(\.id) == ["a", "b", "c"])
        #expect(kept.loose == [other, failing])
        #expect(SidebarFilter().apply(to: sidebar, statuses: statuses, keeping: []) == sidebar)
    }

    @Test func countsEachStatusAndNeedsMeOncePerItem() {
        let counts = SidebarStatusCounts([[.draft, .newCommits], [.ciFailing], [.awaitingReview]])
        #expect(counts.byStatus[.draft] == 1 && counts.byStatus[.ciFailing] == 1)
        #expect(counts.needsMe == 2)
    }

    @MainActor @Test func onlyChangesRequestedPRsCanBeMarkedHandled() {
        let store = AppStore()
        var handled = pr(.changesRequested, number: 2)
        handled.handled = true
        store.remotePRs = [pr(.changesRequested), handled, pr(.ciFailing, number: 3)]
        #expect(store.handleablePR(.pullRequest(repo: "o/r", number: 1))?.number == 1)
        #expect(store.handleablePR(.pullRequest(repo: "o/r", number: 3)) == nil)
        #expect(store.handleablePR(.trial("t")) == nil)
        #expect(HandledAction(prs: [store.remotePRs[0]]).title == "Mark as Handled")
        #expect(HandledAction(prs: [handled]).title == "Unmark as Handled")
        #expect(HandledAction(prs: [store.remotePRs[0], handled]).title == "Mark as Handled")
        #expect(SidebarStatus.of(.pullRequest(handled), review: .unreviewed, quickActionRunning: false) == [.handled])
    }

    private func pr(_ section: PRSection, number: Int = 1) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b", isDraft: section == .draft, section: section, updatedAt: .now)
    }

    private func group(_ id: String, _ items: [ProjectItem]) -> ProjectGroup {
        ProjectGroup(project: Project(id: id, name: id, createdAt: .now), items: items)
    }
}
