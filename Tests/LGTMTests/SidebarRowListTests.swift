import Foundation
import Testing
@testable import LGTMApp

/// The sidebar table's rows, and the steps that take it from one list of them to the next.
struct SidebarRowListTests {
    private let ready = ProjectItem.pullRequest(Self.pr(.readyToMerge, 1))
    private let awaiting = ProjectItem.pullRequest(Self.pr(.awaitingReview, 2))
    private let snoozed = ProjectItem.trial(LocalTrial(
        id: "snoozed", repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main", title: "Snoozed", body: "", createdAt: .now))

    private static func pr(_ section: PRSection, _ number: Int) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b\(number)", isDraft: false, section: section, updatedAt: .now)
    }

    private func rows(
        _ status: SidebarStatus = .snoozed, groups: [ReviewGroup] = [], loose: Bool = false, tails: Set<String> = [],
        collapsed: Set<ProjectID> = [], collapsedGroups: Set<UUID> = [], sections: Set<SidebarSectionKey> = [], searching: Bool = false
    ) -> [SidebarRow] {
        let items = [snoozed, ready, awaiting]
        let project = Project(id: "a", name: "A", createdAt: .now)
        let sidebar = loose
            ? SidebarGrouping(loose: items, looseReviewGroups: groups)
            : SidebarGrouping(groups: [ProjectGroup(project: project, items: items, reviewGroups: groups)])
        let statuses: [ReviewTarget: Set<SidebarStatus>] = [
            ready.target: [.readyToMerge], awaiting.target: [.awaitingReview], snoozed.target: [status],
        ]
        let selection: Set<SidebarSelection> = [.review(snoozed.target)]
        return SidebarLayout(
            sidebar, statuses: statuses, needsUser: [], filter: SidebarFilter(), selection: selection, collapsed: collapsed,
            expandedTails: tails, collapsedSections: sections, collapsedGroups: collapsedGroups
        ).rows(selection: selection, collapsedSections: sections, isSearching: searching, notified: [awaiting.target])
    }

    private func review(_ item: ProjectItem) -> SidebarRow.ID { .review(item.target) }

    @Test func listsAProjectWithItsWaitingRowsFolded() {
        #expect(rows(.notReviewed).map(\.id)
            == [.section(.projects), .project("a"), review(snoozed), review(ready), .waitingToggle("a")])
        #expect(rows(.notReviewed, tails: ["a"]).map(\.id).last == review(awaiting))
        #expect(rows(collapsed: ["a"]).map(\.id) == [.section(.projects), .project("a")])
        #expect(rows(collapsed: ["a"]).last?.isExpanded == false)
        #expect(rows(loose: true).map(\.id) == [.section(.prs), review(ready), .waitingToggle("prs"), review(snoozed)])
    }

    private func rowsWithSnoozedProject(
        shows: Bool = false, selection: Set<SidebarSelection> = [], filter: SidebarFilter = SidebarFilter(), searching: Bool = false
    ) -> [SidebarRow.ID] {
        let sidebar = SidebarGrouping(
            groups: [("later", ready), ("now", awaiting)].map { id, item in
                ProjectGroup(project: Project(id: id, name: id, createdAt: .now), items: [item])
            }, loose: [snoozed])
        let layout = SidebarLayout(
            sidebar, statuses: [ready.target: [.snoozed], awaiting.target: [.myTurn], snoozed.target: [.notReviewed]], needsUser: [],
            filter: filter, selection: selection, collapsed: [], expandedTails: ["later"], snoozedProjects: ["later"],
            showsSnoozedProjects: shows, isSearching: searching)
        let rows = layout.rows(selection: selection, collapsedSections: [], isSearching: searching, notified: [])
        #expect(layout.reviewOrder(selection: selection) == rows.compactMap { $0.selection?.reviewTarget })
        return rows.map(\.id)
    }

    @Test func snoozedProjectsFoldBelowTheOthers() {
        let now: [SidebarRow.ID] = [.section(.projects), .project("now"), review(awaiting)]
        let later: [SidebarRow.ID] = [.project("later"), .waitingToggle("later"), review(ready)]
        let loose: [SidebarRow.ID] = [.section(.prs), review(snoozed)]
        #expect(rowsWithSnoozedProject() == now + [.snoozedProjects] + loose)
        #expect(rowsWithSnoozedProject(shows: true) == now + [.snoozedProjects] + later + loose)
        // The selected one stays, and with no other there is nothing to show.
        #expect(rowsWithSnoozedProject(selection: [.project("later")]) == now + later + loose)
        #expect(rowsWithSnoozedProject(selection: [.review(ready.target)]) == now + later + loose)
        #expect(!rowsWithSnoozedProject(searching: true).contains(.snoozedProjects))
        #expect(rowsWithSnoozedProject(filter: SidebarFilter(statuses: [.snoozed])) == [.section(.projects), .project("later"), review(ready)])
    }

    /// It crosses the waiting toggle as the same row; as another, its old view was left drawn in place.
    @Test func aSelectedReviewThatWakesMoves() {
        let asleep = rows(.snoozed).map(\.id), awake = rows(.notReviewed).map(\.id)
        #expect(asleep == [.section(.projects), .project("a"), review(ready), .waitingToggle("a"), review(snoozed)])
        #expect(RowChange.changes(from: asleep, to: awake) == [.move(from: 4, to: 2)])
    }

    @Test func indentsAGroupsReviewsAndFoldsThem() {
        let group = ReviewGroup(name: "G", members: ["snoozed", "o/r#1"])
        let open = rows(.notReviewed, groups: [group])
        #expect(open.map(\.id) == [
            .section(.projects), .project("a"), .group(group.id), review(snoozed), review(ready), .waitingToggle("a"),
        ])
        #expect(open.map(\.level) == [0, 0, 1, 2, 2, 1])
        #expect(rows(.notReviewed, groups: [group], collapsedGroups: [group.id]).map(\.id)
            == [.section(.projects), .project("a"), .group(group.id), .waitingToggle("a")])
    }

    @Test func aCollapsedSectionShowsItsUnreadCountAndASearchHoldsProjectsOpen() {
        let collapsed = rows(sections: [.projects])
        guard case .section(.projects, count: 1, badge: 1, _)? = collapsed.first?.content else {
            Issue.record("\(collapsed)")
            return
        }
        #expect(collapsed.count == 1 && collapsed[0].isExpanded == false)
        #expect(rows(searching: true).first { $0.id == .project("a") }?.isExpanded == nil)
    }

    @Test func onlyReviewsProjectsGroupsAndThreadsAreSelectable() {
        let selectable = rows(groups: [ReviewGroup(name: "G", members: ["o/r#1"])]).filter { $0.selection != nil }
        #expect(selectable.allSatisfy { row in
            switch row.id {
            case .review, .project, .group: true
            default: false
            }
        })
        #expect(selectable.count == 4)
    }

    // MARK: - Changes

    /// Carries the changes out as `NSTableView` does, `new` rows taking their content from the final list.
    private func apply(_ changes: [RowChange], to old: [Int], new: [Int]) -> [Int] {
        var rows: [Int?] = old
        for change in changes {
            switch change {
            case .remove(let row): rows.remove(at: row)
            case .insert(let row): rows.insert(nil, at: row)
            case .move(let from, let to): rows.insert(rows.remove(at: from), at: to)
            }
        }
        return rows.enumerated().map { $1 ?? (new.indices.contains($0) ? new[$0] : -1) }
    }

    @Test func changesAlwaysReachTheNewRows() {
        for _ in 0..<2000 {
            let old = Array(Array(0..<12).shuffled().prefix(.random(in: 0...12)))
            let new = Array(Array(0..<12).shuffled().prefix(.random(in: 0...12)))
            let changes = RowChange.changes(from: old, to: new)
            #expect(apply(changes, to: old, new: new) == new, "\(old) → \(new)")
            #expect(changes.count { if case .insert = $0 { true } else { false } } == Set(new).subtracting(old).count)
            #expect(changes.count { if case .remove = $0 { true } else { false } } == Set(old).subtracting(new).count)
        }
    }

    @Test func movesOnlyTheRowThatMoved() {
        #expect(RowChange.changes(from: [1, 2, 3, 4], to: [1, 2, 3, 4]) == [])
        #expect(RowChange.changes(from: [1, 2, 3, 4], to: [2, 3, 4, 1]) == [.move(from: 0, to: 3)])
        #expect(RowChange.changes(from: [1, 2, 3, 4], to: [4, 1, 2, 3]) == [.move(from: 3, to: 0)])
        #expect(RowChange.changes(from: [1, 2, 3], to: [1, 9, 3]) == [.remove(at: 1), .insert(at: 1)])
    }
}
