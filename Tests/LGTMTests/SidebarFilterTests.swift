import Foundation
import Testing
@testable import LGTMApp

struct SidebarFilterTests {
    @Test func statusesFollowTheItemKind() {
        let trial = ProjectItem.trial(LocalTrial(
            id: "t", repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main", title: "T", body: "",
            createdAt: .now))
        #expect(SidebarStatus.of(trial, review: .unreviewed, quickActionRunning: false) == [.notReviewed])
        #expect(SidebarStatus.of(trial, review: .waiting, quickActionRunning: true) == [.waitingOnClaude, .quickActionRunning])
        let replied = SidebarStatus.of(trial, review: .replied, quickActionRunning: false)
        #expect(replied == [.claudeReplied] && !SidebarTail.isWaiting(replied) && !replied.isDisjoint(with: SidebarStatus.needsMe))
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

    @Test func storesNeedsMeByName() {
        #expect(SidebarFilter(statuses: SidebarStatus.needsMe).rawValue == "needsMe")
        #expect(SidebarFilter(statuses: SidebarStatus.needsMeNow).rawValue == "needsMeNow")
        #expect(SidebarFilter(rawValue: "needsMeNow").isNeedsMeNow && !SidebarFilter(rawValue: "needsMeNow").isNeedsMe)
        // Saved before My Turn joined the preset.
        #expect(SidebarFilter(rawValue: "notReviewed,newCommits,ciFailing,changesRequested,readyToMerge").isNeedsMe)
        #expect(!SidebarFilter(rawValue: "ciFailing,readyToMerge").isNeedsMe)
    }

    @Test func unreadPresetIsTheUnreadStatusAlone() {
        #expect(FilterPreset.unread.filter.isUnread && SidebarFilter(rawValue: "unread").isUnread)
        #expect(!SidebarFilter(statuses: [.unread, .draft]).isUnread && !FilterPreset.needsMe.filter.isUnread)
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

    @Test func needsMeAndNowListTheProjectsWithNothingLeft() {
        let waiting = ProjectItem.pullRequest(pr(.awaitingReview))
        var archived = group("archived", [])
        archived.project.archived = true
        var busy = group("busy", [])
        busy.project.sessionIds = ["s"]
        let sidebar = SidebarGrouping(groups: [group("waiting", [waiting]), group("done", []), archived, group("working", []), busy])
        let done = sidebar.doneProjects(working: ["working"], busySessions: ["s"])
        #expect(done == ["done"])

        func shown(_ filter: SidebarFilter, selection: Set<SidebarSelection> = []) -> [ProjectGroup] {
            SidebarLayout(
                sidebar, statuses: [waiting.target: [.awaitingReview]], needsUser: [], filter: filter, selection: selection,
                collapsed: [], expandedTails: [], done: done).shown.groups
        }
        let now = FilterPreset.needsMeNow.filter
        #expect(shown(now).map(\.id) == ["done"] && shown(now)[0].isDone)
        // One kept for being selected still has a review waiting, which the filter hides.
        #expect(shown(now, selection: [.project("waiting")]).map(\.isDone) == [false, true])
        #expect(shown(FilterPreset.needsMe.filter).map(\.id) == ["done"] && shown(FilterPreset.unread.filter).isEmpty)
        #expect(shown(SidebarFilter(statuses: SidebarStatus.needsMeNow, priorities: [.high])).isEmpty)
        #expect(shown(SidebarFilter()).filter(\.isDone).map(\.id) == ["done"])
        #expect(now.matching([.project("done"), .project("busy")], statuses: [:], notified: [], inbox: [], done: done) == [.project("done")])
    }

    @Test func countsEachStatusAndNeedsMeOncePerItem() {
        let counts = SidebarStatusCounts([[.draft, .newCommits], [.ciFailing], [.awaitingReview]])
        #expect(counts.byStatus[.draft] == 1 && counts.byStatus[.ciFailing] == 1)
        #expect(counts.needsMe == 2)
    }

    @Test func unreadGoesWithAnyStatusAndCountsInboxThreads() {
        let snoozed = SidebarStatus.of(.pullRequest(pr(.ciFailing)), review: .unreviewed, quickActionRunning: false, snoozed: true, unread: true)
        #expect(snoozed == [.snoozed, .unread])
        #expect(SidebarStatus.of(.pullRequest(pr(.draft)), review: .waiting, quickActionRunning: false, unread: true)
            == [.draft, .waitingOnClaude, .unread])
        let counts = SidebarStatusCounts([[.ciFailing, .unread], [.awaitingReview]], unreadInbox: 2)
        #expect(counts.byStatus[.unread] == 3 && counts.needsMe == 1)
        #expect(SidebarStatusCounts([[.ciFailing]]).byStatus[.unread] == nil)
    }

    @Test func unreadFiltersRowsInProjectsAndPRs() {
        let unreadInProject = ProjectItem.pullRequest(pr(.awaitingReview, number: 1))
        let readInProject = ProjectItem.pullRequest(pr(.ciFailing, number: 2))
        let unreadLoose = ProjectItem.pullRequest(pr(.readyToMerge, number: 3))
        let readLoose = ProjectItem.pullRequest(pr(.readyToMerge, number: 4))
        let sidebar = SidebarGrouping(
            groups: [group("a", [unreadInProject, readInProject]), group("b", [readLoose])], loose: [unreadLoose, readLoose])
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [
            unreadInProject.target: [.awaitingReview, .unread], readInProject.target: [.ciFailing],
            unreadLoose.target: [.readyToMerge, .unread], readLoose.target: [.readyToMerge],
        ]
        let shown = SidebarFilter(statuses: [.unread]).apply(to: sidebar, statuses: statuses, keeping: [])
        #expect(shown.groups.map(\.id) == ["a"] && shown.groups[0].items == [unreadInProject])
        #expect(shown.loose == [unreadLoose])
    }

    @Test func selectedRowsMatchOnlyOnTheirOwnMerits() {
        let unread = ProjectItem.pullRequest(pr(.ciFailing, number: 1))
        let read = ProjectItem.pullRequest(pr(.ciFailing, number: 2))
        let notified = ProjectItem.pullRequest(pr(.awaitingReview, number: 3))
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [unread.target: [.ciFailing, .unread], read.target: [.ciFailing]]
        let items = [thread("1", unread: true), thread("2", unread: false)]
        let selection: Set<SidebarSelection> = [
            .review(unread.target), .review(read.target), .review(notified.target), .inbox("1"), .inbox("2"), .project("a"),
        ]
        let matching = SidebarFilter(statuses: [.unread]).matching(
            selection, statuses: statuses, notified: [notified.target], inbox: items)
        #expect(matching == [.review(unread.target), .review(notified.target), .inbox("1")])
        #expect(SidebarFilter().matching(selection, statuses: statuses, notified: [], inbox: items) == selection)
    }

    @Test func prioritiesNarrowTheStatusesAndStoreBesideThem() {
        let critical = ProjectItem.trial(trial("a", .critical))
        let low = ProjectItem.trial(trial("b", .low))
        let unset = ProjectItem.trial(trial("c", nil))
        let failing = ProjectItem.pullRequest(pr(.ciFailing))
        let sidebar = SidebarGrouping(groups: [group("a", [critical, low]), group("b", [unset])], loose: [failing])
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [
            critical.target: [.waitingOnClaude], low.target: [.notReviewed], unset.target: [.notReviewed], failing.target: [.ciFailing],
        ]
        let urgent = SidebarFilter(priorities: [.critical, .high])
        #expect(urgent.isActive && urgent.apply(to: sidebar, statuses: statuses, keeping: []).items == [critical])
        #expect(urgent.apply(to: sidebar, statuses: statuses, keeping: [], notified: [failing.target]).items == [critical, failing])
        let both = SidebarFilter(statuses: SidebarStatus.needsMe, priorities: [.critical, .low])
        #expect(both.apply(to: sidebar, statuses: statuses, keeping: []).items == [low])
        #expect(both.matching(
            [.review(critical.target), .review(low.target)], statuses: statuses,
            priorities: [critical.target: .critical, low.target: .low], notified: [], inbox: []) == [.review(low.target)])
        #expect(both.rawValue == "needsMe,priority:critical,priority:low" && SidebarFilter(rawValue: both.rawValue) == both)
        #expect(SidebarFilter(rawValue: urgent.rawValue) == urgent && both.summary == "Needs Me, Critical, Low")
        // The waiting one stays folded: no status was picked.
        let layout = SidebarLayout(
            sidebar, statuses: statuses, needsUser: [], filter: urgent, selection: [], collapsed: [], expandedTails: [])
        #expect(layout.groups[0].tail.waiting == [critical] && layout.loose == nil)
    }

    @Test func presetsKeepThePrioritiesButAllClearsThem() {
        var filter = SidebarFilter(priorities: [.high])
        #expect(!FilterPreset.all.isSelected(in: filter))
        FilterPreset.needsMe.apply(to: &filter)
        #expect(filter == SidebarFilter(statuses: SidebarStatus.needsMe, priorities: [.high]) && FilterPreset.needsMe.isSelected(in: filter))
        FilterPreset.all.apply(to: &filter)
        #expect(!filter.isActive && FilterPreset.all.isSelected(in: filter))
    }

    @Test func onlyUnreadNarrowsTheInbox() {
        let items = [thread("1", unread: true), thread("2", unread: false), thread("3", unread: false)]
        #expect(SidebarFilter(statuses: [.unread]).inbox(items, selected: ["3"]).map(\.id) == ["1", "3"])
        #expect(SidebarFilter(statuses: [.ciFailing, .unread]).inbox(items, selected: []).map(\.id) == ["1"])
        #expect(SidebarFilter(statuses: SidebarStatus.needsMe).inbox(items, selected: []) == items)
        #expect(SidebarFilter().inbox(items, selected: []) == items)
        #expect(SidebarFilter(rawValue: "unread,draft").statuses == [.unread, .draft])
    }

    @Test func waitingItemsGoToTheTail() {
        #expect(SidebarTail.isWaiting([.awaitingReview]) && SidebarTail.isWaiting([.handled]))
        #expect(SidebarTail.isWaiting([.draft, .waitingOnClaude]) && SidebarTail.isWaiting([.waitingOnClaude, .quickActionRunning]))
        #expect(!SidebarTail.isWaiting([.draft, .notReviewed]) && !SidebarTail.isWaiting([.ciFailing, .quickActionRunning]))
        #expect(!SidebarTail.isWaiting([.draft]) && !SidebarTail.isWaiting([]))

        let failing = ProjectItem.pullRequest(pr(.ciFailing, number: 1))
        let awaiting = ProjectItem.pullRequest(pr(.awaitingReview, number: 2))
        let replied = ProjectItem.pullRequest(pr(.draft, number: 3))
        let ready = ProjectItem.pullRequest(pr(.readyToMerge, number: 4))
        let handled = ProjectItem.pullRequest(pr(.changesRequested, number: 5))
        let items = [failing, awaiting, replied, ready, handled]
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [
            failing.target: [.ciFailing], awaiting.target: [.awaitingReview], replied.target: [.draft, .waitingOnClaude],
            ready.target: [.readyToMerge], handled.target: [.handled],
        ]
        let tail = SidebarTail(items, statuses: statuses, needsUser: [replied.target])
        #expect(tail.actionable == [failing, replied, ready])
        #expect(tail.waiting == [awaiting, handled])

        let flat = SidebarTail(items, statuses: statuses, needsUser: [], filter: SidebarFilter(statuses: [.ciFailing]))
        #expect(flat.actionable == items && flat.waiting.isEmpty)
    }

    @Test func aDraftWaitsOnWhoeverATrialWould() {
        let (draft, trial) = (ProjectItem.pullRequest(pr(.draft)), ProjectItem.trial(trial("a", nil)))
        for review in [ReviewStatus.unreviewed, .waiting, .replied, .newCommits] {
            for running in [false, true] {
                let (ofDraft, ofTrial) = (
                    SidebarStatus.of(draft, review: review, quickActionRunning: running),
                    SidebarStatus.of(trial, review: review, quickActionRunning: running))
                #expect(ofDraft == ofTrial.union([.draft]))
                #expect(SidebarTail.isWaiting(ofDraft) == SidebarTail.isWaiting(ofTrial))
                #expect(SidebarFilter(statuses: SidebarStatus.needsMe).matches(ofDraft) == (review != .waiting))
            }
        }
        #expect(Glyph(item: draft).color == Glyph(item: trial).color)
        #expect(SidebarStatus.clusters.first { $0.statuses.contains(.draft) }?.title == "You")
        #expect(Set(SidebarStatus.clusters.flatMap(\.statuses)) == Set(SidebarStatus.allCases))
    }

    @Test func collapsedTailKeepsTheSelectedItem() {
        let awaiting = ProjectItem.pullRequest(pr(.awaitingReview, number: 1))
        let handled = ProjectItem.pullRequest(pr(.changesRequested, number: 2))
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [awaiting.target: [.awaitingReview], handled.target: [.handled]]
        let tail = SidebarTail([awaiting, handled], statuses: statuses, needsUser: [])
        #expect(tail.actionable.isEmpty)
        #expect(tail.shownWaiting(expanded: false, selection: []).isEmpty && tail.hiddenCount(expanded: false, selection: []) == 2)
        let selected: Set<SidebarSelection> = [.review(handled.target)]
        #expect(tail.shownWaiting(expanded: false, selection: selected) == [handled])
        #expect(tail.hiddenCount(expanded: false, selection: selected) == 1)
        #expect(tail.shownWaiting(expanded: true, selection: selected) == [awaiting, handled])
        #expect(tail.hiddenCount(expanded: true, selection: selected) == 0)
    }

    @MainActor @Test func onlyChangesRequestedPRsCanBeMarkedHandled() throws {
        let store = AppStore(db: try TestDatabase.make())
        var handled = pr(.changesRequested, number: 2)
        handled.handled = true
        store.remotePRs = [pr(.changesRequested), handled, pr(.ciFailing, number: 3)]
        #expect(store.handleablePR(.pullRequest(PullRequestRef(repo: "o/r", number: 1)))?.number == 1)
        #expect(store.handleablePR(.pullRequest(PullRequestRef(repo: "o/r", number: 3))) == nil)
        #expect(store.handleablePR(.trial("t")) == nil)
        #expect(HandledAction(prs: [store.remotePRs[0]]).title == "Mark as Handled")
        #expect(HandledAction(prs: [handled]).title == "Unmark as Handled")
        #expect(HandledAction(prs: [store.remotePRs[0], handled]).title == "Mark as Handled")
        #expect(SidebarStatus.of(.pullRequest(handled), review: .unreviewed, quickActionRunning: false) == [.handled])
    }

    /// Activity, even Claude replying, doesn't pull a snoozed item out of the tail or into Needs Me.
    @Test func snoozedItemsGoToTheTail() {
        let item = ProjectItem.pullRequest(pr(.changesRequested))
        let statuses = SidebarStatus.of(item, review: .unreviewed, quickActionRunning: false, snoozed: true)
        #expect(statuses == [.snoozed])
        #expect(!SidebarFilter(statuses: SidebarStatus.needsMe).matches(statuses))
        let tail = SidebarTail([item], statuses: [item.target: statuses], needsUser: [item.target])
        #expect(tail.waiting == [item] && tail.actionable.isEmpty)
    }

    /// Next/Previous Review walks the rows as drawn: collapsed projects and tails skipped, the filter applied.
    @Test func reviewOrderFollowsTheVisibleRows() {
        let failing = ProjectItem.pullRequest(pr(.ciFailing, number: 1))
        let awaiting = ProjectItem.pullRequest(pr(.awaitingReview, number: 2))
        let hidden = ProjectItem.pullRequest(pr(.readyToMerge, number: 3))
        let ready = ProjectItem.pullRequest(pr(.readyToMerge, number: 4))
        let handled = ProjectItem.pullRequest(pr(.changesRequested, number: 5))
        let draft = ProjectItem.pullRequest(pr(.draft, number: 6))
        let sidebar = SidebarGrouping(
            groups: [group("a", [awaiting, failing]), group("b", [hidden]), group("c", [draft])], loose: [handled, ready])
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [
            failing.target: [.ciFailing], awaiting.target: [.awaitingReview], hidden.target: [.readyToMerge],
            ready.target: [.readyToMerge], handled.target: [.handled], draft.target: [.draft, .notReviewed],
        ]
        #expect(order(sidebar, statuses) == [failing, draft, ready].map(\.target))
        #expect(order(sidebar, statuses, expanded: ["a", SidebarLayout.looseKey]) == [failing, awaiting, draft, ready, handled].map(\.target))
        #expect(order(sidebar, statuses, selection: [.review(awaiting.target)]) == [failing, awaiting, draft, ready].map(\.target))
        let needsMe = SidebarFilter(statuses: SidebarStatus.needsMe)
        #expect(order(sidebar, statuses, filter: needsMe) == [failing, draft, ready].map(\.target))
        #expect(order(sidebar, statuses, filter: SidebarFilter(statuses: [.awaitingReview, .handled])) == [awaiting, handled].map(\.target))

        let layout = SidebarLayout(
            sidebar, statuses: statuses, needsUser: [], filter: needsMe, selection: [], collapsed: ["b"], expandedTails: [])
        #expect(layout.groups.map(\.id) == ["a", "b", "c"] && layout.groups[1].isCollapsed)
        #expect(layout.loose?.tail.actionable == [ready])

        let folded = SidebarLayout(
            sidebar, statuses: statuses, needsUser: [], filter: SidebarFilter(), selection: [], collapsed: [], expandedTails: [],
            collapsedSections: [.projects])
        #expect(folded.reviewOrder(selection: []) == [ready].map(\.target))
    }

    private func order(
        _ sidebar: SidebarGrouping, _ statuses: [ReviewTarget: Set<SidebarStatus>], filter: SidebarFilter = SidebarFilter(),
        selection: Set<SidebarSelection> = [], expanded: Set<String> = []
    ) -> [ReviewTarget] {
        SidebarLayout(
            sidebar, statuses: statuses, needsUser: [], filter: filter, selection: selection, collapsed: ["b"], expandedTails: expanded
        ).reviewOrder(selection: selection)
    }

    private func trial(_ id: String, _ priority: TrialPriority?) -> LocalTrial {
        LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: id, baseRef: "origin/main", title: id, body: "", createdAt: .now,
            priority: priority)
    }

    private func pr(_ section: PRSection, number: Int = 1) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b", isDraft: section == .draft, section: section, updatedAt: .now)
    }

    private func thread(_ id: String, unread: Bool) -> InboxItem {
        InboxItem(
            id: id, reason: "mention", kind: .issue, title: "T\(id)", repo: "o/r", number: 1,
            url: URL(string: "https://github.com/o/r/issues/1")!, updatedAt: .now, unread: unread)
    }

    private func group(_ id: String, _ items: [ProjectItem]) -> ProjectGroup {
        ProjectGroup(project: Project(id: id, name: id, createdAt: .now), items: items)
    }
}
