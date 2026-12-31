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
        try ProjectRecords.save(Project(id: "p", name: "Rollout", createdAt: Self.day.addingTimeInterval(-900), pullRequests: ["o/r#1", "o/r#2"]), in: db)
        store.localTrials = [trial("low", .low, age: 1), trial("critical", .critical, age: 50), trial("none", nil, age: 2)]
        store.remotePRs = [
            pr(1, .awaitingReview, age: 3), pr(2, .ciFailing, age: 4), pr(3, .readyToMerge, age: 5), pr(4, .changesRequested, age: 6),
            pr(5, .awaitingReview, age: 7), pr(6, .draft, age: 8),
        ]
        projects.reload()
        store.snooze([store.remotePRs[3].target], wake: .until(.now.addingTimeInterval(86_400)), note: nil)
    }

    private func trial(_ id: String, _ priority: TrialPriority?, age: Double) -> LocalTrial {
        var trial = LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: id, baseRef: "origin/main", title: "Trial \(id)", body: "",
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

    @Test(arguments: [SidebarSort.newest, .priority], ["", "rollout", "trial", "PR 4"])
    func bothListsShowTheSameReviews(sort: SidebarSort, query: String) throws {
        store.sidebarSort = sort
        defer { UserDefaults.standard.removeObject(forKey: Preferences.sidebarSortKey) }
        let search = SidebarSearch(query)
        let sidebar = search.apply(to: store.sidebar)
        let statuses = hub.sidebarStatuses(sidebar, quickActions: runner, snoozed: store.snoozedTargets)
        let index = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(publisher.index(documents: [:])))
        let scope = index.scoped(search: search, showsArchived: false, showsInbox: true, sort: sort)
        #expect(scope.counts == SidebarStatusCounts(statuses.values, priorities: sidebar.items.compactMap(\.priority)))
        #expect(!sidebar.items.isEmpty)

        for filter in Self.filters {
            let layout = SidebarLayout(
                sidebar, statuses: statuses, needsUser: hub.needsUser(statuses, quickActions: runner), filter: filter, selection: [],
                collapsed: [], expandedTails: [])
            let tails = layout.groups.map(\.tail) + (layout.loose.map { [$0.tail] } ?? [])
            let folds = scope.applying(filter, sort: sort).sections.map { $0.rows(for: filter) }
            try #require(tails.count == folds.count, "\(filter.rawValue)")
            for (mac, phone) in zip(tails, folds) {
                // The documented difference: a chosen status shows its snoozed matches on the Mac only.
                let apart = filter.revealsWaiting ? Set(phone.snoozed.map(\.key)) : []
                #expect(mac.waiting.map(\.target.storageKey) == phone.folded.map(\.key).filter { !apart.contains($0) }, "\(filter.rawValue)")
                #expect(mac.actionable.map(\.target.storageKey).filter { !apart.contains($0) } == phone.visible.map(\.key), "\(filter.rawValue)")
                #expect(mac.waiting.count + mac.actionable.count == phone.visible.count + phone.folded.count, "\(filter.rawValue)")
            }
        }
    }
}
