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
        let hub = ReviewHub(store: store)
        #expect(hub.badgeCount(inbox: .nothing, rows: .needsMe) == 1)
        // The failing PR already counts; the awaiting one counts once for both its threads; #9 counts in the Inbox.
        #expect(hub.badgeCount(inbox: .unread, rows: .needsMe) == 3)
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

    @Test func doneSelectsTheRowShownBelow() {
        var items = (1...4).map { thread("\($0)", number: $0) }
        for index in items.indices { items[index].unread = false }
        // The selected read thread "3" sits on top, above the read ones the footer shows.
        let rows = InboxRows(items, selected: ["3"])
        #expect(rows.order(showsRead: true) == ["3", "1", "2", "4"])
        #expect(rows.order(showsRead: false) == ["3"])
        let listed: Set<InboxItem.ID> = ["1", "2", "4"]
        #expect(InboxRows.successor(of: ["3"], in: rows.order(showsRead: true), listed: listed) == "1")
        #expect(InboxRows.successor(of: ["3"], in: rows.order(showsRead: false), listed: listed) == nil)
        #expect(InboxRows.successor(of: ["4"], in: ["1", "2", "4"], listed: ["1", "2"]) == "2")
    }

    @MainActor @Test func aThreadLeavingTheInboxHandsOverTheSelectionAtOnce() throws {
        let store = AppStore(db: try TestDatabase.make())
        let hub = ReviewHub(store: store)
        let items = (1...3).map { thread("\($0)", number: $0) }
        store.inbox = items
        #expect(hub.navigation.selectedItems.isEmpty)
        hub.navigation.selectedItems = [.inbox("2")]
        hub.reviewsChanged()
        store.inbox = [items[0], items[2]]
        #expect(hub.navigation.selectedItems == [.inbox("3")])
        store.inbox = [items[0]]
        #expect(hub.navigation.selectedItems == [.inbox("1")])
    }

    @MainActor @Test func theLastShownThreadLeavesNothingSelected() throws {
        let store = AppStore(db: try TestDatabase.make())
        let hub = ReviewHub(store: store)
        store.remotePRs = [pr(.awaitingReview, number: 9)]
        var items = (1...3).map { thread("\($0)", number: $0) }
        items[2].unread = false
        store.inbox = items
        hub.navigation.selectedItems = [.inbox("1")]
        hub.reviewsChanged()
        // Read while selected, "1" folds away with "3" once "2" is selected.
        items[0].unread = false
        store.inbox = items
        hub.navigation.selectedItems = [.inbox("2")]
        store.inbox = [items[0], items[2]]
        #expect(hub.navigation.selectedItems.isEmpty)
        // The window calls again for the same change, and later for others.
        hub.reviewsChanged()
        store.remotePRs.append(pr(.ciFailing, number: 10))
        hub.reviewsChanged()
        #expect(hub.navigation.selectedItems.isEmpty)
    }

    @MainActor @Test func onlyALaunchSelectsTheFirstReview() throws {
        let store = AppStore(db: try TestDatabase.make())
        let hub = ReviewHub(store: store)
        hub.reviewsChanged()
        let (first, second) = (pr(.ciFailing, number: 1), pr(.ciFailing, number: 2))
        store.remotePRs = [first, second]
        hub.reviewsChanged()
        #expect(hub.navigation.selection == hub.navigation.targets.first)
        store.remotePRs.removeAll { $0.target == hub.navigation.selection }
        hub.reviewsChanged()
        #expect(hub.navigation.selectedItems.isEmpty && hub.navigation.targets.count == 1)
    }

    @Test func threadsClaudeWorksOnStayOnTop() {
        var items = (1...4).map { thread("\($0)", number: $0) }
        for index in items.indices where index != 1 { items[index].unread = false }
        let rows = InboxRows(items, selected: [], active: ["4"])
        #expect(rows.order(showsRead: false) == ["4", "2"])
        #expect(rows.read.map(\.id) == ["1", "3"])
    }

    @MainActor @Test func phonePublishesAllThreadsAndFoldsArchivedNotificationsOnlyWhenShown() throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        let hub = ReviewHub(store: store)
        let publisher = RemotePublisher(projects: projects, actions: .offline(hub, QuickActionRunner(projects: projects)),
                                        issues: IssueConversations())
        let archived = pr(.awaitingReview, number: 1)
        store.remotePRs = [archived, pr(.ciFailing, number: 2)]
        store.projects = [
            Project(id: "one", name: "Same", createdAt: .now, pullRequests: [archived.id], archived: true),
            Project(id: "two", name: "Same", createdAt: .now, pullRequests: [store.remotePRs[1].id]),
        ]
        store.inbox = (1...152).map { thread(String($0), number: $0) }
        let index = publisher.index(documents: [:])
        let copy = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(index))
        let current = copy.filtered(by: SidebarFilter())
        #expect(current.sections.map(\.id) == ["project:two"])
        #expect(current.inbox.count == 151 && current.inbox.first?.id == "1")
        let full = copy.scoped(search: SidebarSearch("same"), showsArchived: true, showsInbox: true, sort: .newest)
        #expect(Set(full.sections.map(\.id)) == ["project:one", "project:two"])
        #expect(full.sections.allSatisfy { $0.items.first?.notified == true })
        let all = copy.scoped(search: SidebarSearch(""), showsArchived: true, showsInbox: true, sort: .newest)
        #expect(all.inbox.count == 150 && all.inbox.first?.id == "3")
        let search = copy.scoped(search: SidebarSearch("O/R #152"), showsArchived: false, showsInbox: true, sort: .newest)
        #expect(search.inbox.map(\.id) == ["152"] && search.sections.isEmpty)
    }

    @MainActor @Test func phoneGetsTheInboxUnreadNeedsMeNowThenPullRequestsThenTrialsWithinTheLimit() throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let projects = ProjectStore(store: store, db: db)
        let publisher = RemotePublisher(projects: projects, actions: .offline(ReviewHub(store: store), QuickActionRunner(projects: projects)),
                                        issues: IssueConversations())
        // The least urgent are the newest, so the sidebar's own order would put them first.
        let now = Date.now
        store.localTrials = [trial("critical", .critical, at: now - 900), trial("high", .high, at: now - 800),
                             trial("unread", .low, at: now - 700), trial("old", .critical, project: "old", at: now)]
            + (0..<300).map { trial("low\($0)", .low, at: now - Double($0)) }
        store.projects = [Project(id: "old", name: "Old", createdAt: now, archived: true)]
        store.remotePRs = [pr(.awaitingReview, number: 1), pr(.ciFailing, number: 2), pr(.awaitingReview, number: 3)]
        store.remotePRs[2].hasNoReviewers = true
        for id in ["unread", "low299"] {
            let target = ReviewTarget.trial(id)
            try db.execute("INSERT INTO reviews (review_key) VALUES (?)", target.storageKey)
            try ReplyRecords.add(to: target.storageKey, comment: nil, body: "Done", in: db)
            if id == "low299" { store.replyStore.reload(); try store.replyStore.markRead(target) }
        }
        store.replyStore.reload()
        store.inbox = [thread("read", number: 10), thread("new", number: 11)]
        store.inbox[0].unread = false

        let limit = PhonePreferences.publishedReviewLimit
        func pull(_ number: Int) -> ReviewTarget { .pullRequest(PullRequestRef(repo: "o/r", number: number)) }
        let targets = publisher.targetsToPublish()
        #expect(targets.count == limit)
        #expect(targets.prefix(3) == [pull(11), pull(10), .trial("unread")])
        #expect(Set(targets[3..<5]) == [pull(2), pull(3)])
        #expect(targets[5..<9] == [pull(1), .trial("critical"), .trial("high"), .trial("low0")])
        #expect(!targets.contains(.trial("old")))

        // With room to spare, archived projects close the list.
        store.localTrials.removeAll { $0.id.hasPrefix("low") }
        for showsArchived in [false, true] {
            store.showsArchivedProjects = showsArchived
            #expect(publisher.targetsToPublish().suffix(3) == [.trial("critical"), .trial("high"), .trial("old")])
        }
    }

    private func trial(_ id: String, _ priority: TrialPriority, project: ProjectID? = nil, at date: Date) -> LocalTrial {
        LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: "b-\(id)", baseRef: "origin/main", title: id, body: "",
            sessionId: nil, draftPRNumber: nil, draftPRRepo: nil, projectId: project, createdAt: date, priority: priority)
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
