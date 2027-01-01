import Foundation
import Testing
import LGTMSync
@testable import LGTMApp

/// The Mac's sidebar and the phone's list show the same reviews, in the same order and counts, from the same data.
@MainActor
struct ListParityTests {
    private static let day = Date(timeIntervalSince1970: 1_800_000_000)
    private let store: AppStore
    private let publisher: RemotePublisher
    private let hub: ReviewHub
    private let runner: QuickActionRunner

    init() throws {
        let db = try TestDatabase.make()
        store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        hub = ReviewHub(store: store)
        runner = QuickActionRunner(projects: projects, db: db)
        publisher = RemotePublisher(projects: projects, actions: .offline(hub, runner), issues: IssueConversations())
        let created = Self.day.addingTimeInterval(-900)
        for project in [
            Project(id: "p", name: "Rollout", createdAt: created, pullRequests: ["o/r#1", "o/r#2", "o/r#8", "o/r#9"]),
            Project(id: "done", name: "Rollout done", createdAt: created),
            Project(id: "old", name: "Rollout archive", createdAt: created, pullRequests: ["o/r#7"], archived: true),
            Project(id: "later", name: "Rollout later", createdAt: created, pullRequests: ["o/r#10", "o/r#11"]),
        ] { try ProjectRecords.save(project, in: db) }
        store.localTrials = [
            trial("low", .low, on: "critical", age: 1), trial("critical", .critical, age: 50), trial("none", nil, age: 2),
        ]
        store.remotePRs = [
            pr(1, .awaitingReview, age: 3), pr(2, .ciFailing, age: 4), pr(3, .readyToMerge, age: 5), pr(4, .changesRequested, age: 6),
            pr(5, .awaitingReview, age: 7), pr(6, .draft, age: 8), pr(7, .awaitingReview, age: 9), pr(8, .awaitingReview, age: 10),
            pr(9, .readyToMerge, age: 11), pr(10, .ciFailing, age: 0), pr(11, .readyToMerge, age: 12),
        ]
        (store.hasReadPullRequests, store.hasReadSessionIndex) = (true, true)
        // Unread on a waiting row, on an archived project's and on no row; read on another row and on none.
        store.inbox = [thread(5), thread(7), thread(10), thread(50), thread(1, unread: false), thread(51, unread: false)]
        projects.reload()
        // Shown whole for one of them, waiting whole, and holding one snoozed until another merges.
        try projects.createGroup(name: "Mixed", of: [1, 2].map(target))
        try projects.createGroup(name: "Waiting", of: [8, 9].map(target))
        try projects.createGroup(name: "Trials", of: [.trial("none"), target(3)])
        store.snoozes = [
            target(4).snoozeKey: SnoozeRecord(wake: .until(.distantFuture), note: nil, at: Self.day),
            target(9).snoozeKey: SnoozeRecord(wake: .merged([PullRequestRef(repo: "o/r", number: 8)]), note: nil, at: Self.day),
            SnoozeSubject.project("later").key: SnoozeRecord(wake: .until(.distantFuture), note: nil, at: Self.day),
            "none": SnoozeRecord(wake: .merged([PullRequestRef(repo: "o/r", number: 3)]), note: nil, at: Self.day),
        ]
    }

    private func target(_ number: Int) -> ReviewTarget { .pullRequest(PullRequestRef(repo: "o/r", number: number)) }

    private func thread(_ number: Int, unread: Bool = true) -> InboxItem {
        InboxItem(
            id: "t\(number)", reason: "author", kind: .pullRequest, title: "PR \(number)", repo: "o/r", number: number,
            url: URL(string: "https://github.com/o/r/pull/\(number)")!, updatedAt: Self.day, unread: unread)
    }

    private func trial(_ id: String, _ priority: TrialPriority?, on base: String = "main", age: Double) -> LocalTrial {
        var trial = LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: id, baseRef: "origin/\(base)", title: "Trial \(id)", body: "",
            createdAt: Self.day.addingTimeInterval(-age))
        trial.priority = priority
        return trial
    }

    private func pr(_ number: Int, _ section: PRSection, age: Double) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b\(number)", isDraft: section == .draft, section: section, updatedAt: Self.day.addingTimeInterval(-age))
    }

    private static let filters = FilterPreset.allCases.map(\.filter) + SidebarStatus.allCases.map { SidebarFilter(statuses: [$0]) }
        + [SidebarFilter(priorities: [.critical]), SidebarFilter(statuses: SidebarStatus.needsMe, priorities: [.low])]

    /// A list's rows as drawn: a review's key, or its group's name with those of its reviews.
    private static func drawn<Item>(_ rows: [ReviewListRow<Item>], without hidden: Set<String> = [], key: (Item) -> String) -> [[String]] {
        rows.compactMap { row in
            switch row {
            case .item(let item): hidden.contains(key(item)) ? nil : [key(item)]
            case .group(let group, let items): [group.name] + items.map(key).filter { !hidden.contains($0) }
            }
        }
    }

    @Test(arguments: [SidebarSort.newest, .priority], ["", "rollout", "trial", "PR 4", "mixed"])
    func bothListsShowTheSameReviews(sort: SidebarSort, query: String) throws {
        store.sidebarSort = sort
        defer { UserDefaults.standard.removeObject(forKey: Preferences.sidebarSortKey) }
        for showsArchived in [false, true] {
            store.showsArchivedProjects = showsArchived
            try compareLists(search: SidebarSearch(query), sort: sort)
        }
    }

    /// The Mac's side as `Sidebar` puts it together, the phone's as `IndexView` does.
    private func compareLists(search: SidebarSearch, sort: SidebarSort) throws {
        let sidebar = search.apply(to: store.sidebar)
        let notified = store.inboxFolding.unreadRows
        let statuses = hub.sidebarStatuses(sidebar, quickActions: runner, snoozed: store.snoozedTargets, unread: notified)
        let threads = store.inboxList.filter { !search.isActive || search.matches($0) }
        let index = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(publisher.index(documents: [:])))
        let scope = index.scoped(search: search, showsArchived: store.showsArchivedProjects, showsInbox: true, sort: sort)
        #expect(scope.counts == SidebarStatusCounts(
            statuses.values, priorities: sidebar.items.compactMap(\.priority), unreadInbox: threads.count(where: \.unread)))
        #expect(!sidebar.items.isEmpty)

        for filter in Self.filters {
            let layout = SidebarLayout(
                sidebar, statuses: statuses, needsUser: hub.needsUser(statuses, quickActions: runner), filter: filter, selection: [],
                collapsed: [], expandedTails: [], snoozedOnGroup: store.snoozedOnGroup, notified: notified,
                done: hub.doneProjects(sidebar, quickActions: runner), snoozedProjects: store.snoozedProjects,
                showsSnoozedProjects: true, isSearching: search.isActive)
            let shown = scope.applying(filter, sort: sort)
            let label = Comment(rawValue: filter.rawValue)
            #expect(shown.inbox.map(\.id) == filter.inbox(threads, selected: []).map(\.id), label)
            let folded = shown.folded(filter, searching: search.isActive)
            let phoneSections = folded.projects.listed + folded.projects.snoozed + folded.loose
            let sections = layout.groups + layout.snoozed + (layout.loose.map { [$0] } ?? [])
            #expect(layout.snoozed.map(\.id) == folded.projects.snoozed.map(\.projectID), label)
            #expect(phoneSections.map(\.title) == sections.map { $0.group?.project.name ?? "Reviews" }, label)
            try #require(sections.count == phoneSections.count, label)
            for (section, onPhone) in zip(sections, phoneSections) {
                let (mac, phone) = (section.tail, onPhone.rows(for: filter))
                // The documented difference: a chosen status shows its snoozed matches on the Mac only.
                let apart = filter.revealsWaiting ? Set(phone.snoozed.map(\.key)) : []
                #expect(mac.waiting.map(\.target.storageKey) == phone.folded.map(\.key).filter { !apart.contains($0) }, label)
                #expect(mac.actionable.map(\.target.storageKey).filter { !apart.contains($0) } == phone.visible.map(\.key), label)
                #expect(mac.waiting.count + mac.top.count == phone.top.count + phone.folded.count, label)
                let top = Self.drawn(section.rows(selection: []).top, without: apart, key: \.target.storageKey)
                #expect(top == Self.drawn(onPhone.listRows(phone).top, key: \.key), label)
            }
        }
    }
}
