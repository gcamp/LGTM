import Foundation
import Testing
import LGTMSync
@testable import LGTMApp

struct PhoneIndexTests {
    private static let date = Date(timeIntervalSince1970: 1_800_000_000)

    private static func row(_ number: Int, _ statuses: Set<SidebarStatus>, notified: Bool = false) -> RemoteIndex.Item {
        RemoteIndex.Item(
            key: "r\(number)", target: .pullRequest(repo: "o/r", number: number), title: "PR \(number)", subtitle: "o/r#\(number)",
            status: nil, needsAttention: false, headSha: nil, url: nil, updatedAt: date, statuses: statuses, notified: notified)
    }

    private static func thread(_ id: String, unread: Bool, replies: Int = 0) -> RemoteIndex.InboxEntry {
        RemoteIndex.InboxEntry(
            id: id, title: id, subtitle: "o/r · Mention", unread: unread, url: nil, updatedAt: date, reviewKey: nil, unreadReplies: replies)
    }

    private static let index = RemoteIndex(
        generatedAt: date, macName: "Mac",
        sections: [
            .init(title: "A", items: [row(1, [.ciFailing]), row(2, [.awaitingReview], notified: true), row(3, [.unread, .myTurn])]),
            .init(title: "B", items: [row(4, [.snoozed])]),
        ],
        inbox: [thread("read", unread: false), thread("unread", unread: true), thread("replied", unread: false, replies: 2)])

    @Test func anOlderMacsIndexReadsWithNoStatusesOrUnreadReplies() throws {
        let json = """
            {"generatedAt": 0, "macName": "Mac", "sections": [{"title": "A", "items": [{"key": "k",
              "target": {"trial": {"_0": "t"}}, "title": "T", "subtitle": "s", "needsAttention": true, "isSnoozed": false,
              "updatedAt": 0, "can": {"approve": false, "merge": false, "autoMerge": false, "sendToGitHub": false, "quickActions": []}}]}],
             "inbox": [{"id": "1", "title": "T", "subtitle": "s", "unread": true, "updatedAt": 0}]}
            """
        let index = try JSONDecoder().decode(RemoteIndex.self, from: Data(json.utf8))
        let item = try #require(index.item(key: "k"))
        #expect(item.statuses.isEmpty && item.unreadReplies == 0 && !item.notified && !item.isWaiting && !item.backFromSnooze)
        #expect(item.notifications.isEmpty)
        #expect(index.inbox[0].unreadReplies == 0 && index.inbox[0].isUnread && index.inbox[0].reason == nil)
    }

    @Test func aTrialMovesOnToItsPROnceThatHasAPage() throws {
        var index = Self.index
        index.sections[0].items[1].publishedFrom = "r1"
        index.sections[0].items[1].document = DocumentRef(id: "d", hash: "h")
        // The trial is still listed.
        #expect(index.published(from: "r1") == nil)
        index.sections[0].items.remove(at: 0)
        #expect(index.published(from: "r1")?.key == "r2" && index.published(from: "r2") == nil)
        let sent = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(index))
        #expect(sent.published(from: "r1")?.key == "r2")
        index.sections[0].items[0].document = nil
        #expect(index.published(from: "r1") == nil)
    }

    /// Every field an older Mac may leave out, dropped from what this one sends.
    private static func fromAnOlderMac(_ index: RemoteIndex) throws -> RemoteIndex {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(index)) as? [String: Any])
        let sections = try #require(json["sections"] as? [[String: Any]])
        json["sections"] = sections.map { section in
            var older = section.filter { ["title", "items"].contains($0.key) }
            older["items"] = (section["items"] as? [[String: Any]])?.map { item in
                item.filter { ["key", "target", "title", "subtitle", "needsAttention", "isSnoozed", "updatedAt", "can"].contains($0.key) }
            }
            return older
        }
        json["inbox"] = (json["inbox"] as? [[String: Any]])?.map { thread in
            thread.filter { ["id", "title", "subtitle", "unread", "updatedAt"].contains($0.key) }
        }
        return try JSONDecoder().decode(RemoteIndex.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test(arguments: [SidebarSort.newest, .priority])
    func anOlderMacsListStillSortsSearchesFiltersAndFolds(sort: SidebarSort) throws {
        var index = Self.index
        index.sections[0].lastActivity = Self.date
        index.sections[0].items[0].priority = .low
        index.sections[0].items[1].isWaiting = true
        index.sections[0].groups = [.init(group: ReviewGroup(name: "G", members: ["r1", "r2"]), progress: nil)]
        index.sections[1].items[0].isSnoozed = true
        let older = try Self.fromAnOlderMac(index)

        // Its order stands: nothing says which section or row is newer or more urgent, and equal dates keep theirs.
        let all = older.filtered(by: SidebarFilter(), sort: sort)
        #expect(all.sections.map(\.title) == ["A", "B"] && all.inbox.map(\.id) == ["read", "unread", "replied"])
        let folds = all.sections.map { $0.rows(for: SidebarFilter()) }
        #expect(folds[0].visible.map(\.key) == ["r1", "r2", "r3"] && folds[0].folded.isEmpty)
        #expect(folds[1].snoozed.map(\.key) == ["r4"] && folds[1].top.isEmpty)
        #expect(all.sections[0].listRows(folds[0]).top.count == 3)

        #expect(older.filtered(by: SidebarFilter(statuses: SidebarStatus.needsMe), sort: sort).sections.isEmpty)
        #expect(older.filtered(by: SidebarFilter(statuses: [.unread]), sort: sort).inbox.map(\.id) == ["unread"])
        #expect(older.counts[.needsMe] == 0 && older.counts[.unread] == 1)
        // Without the Mac's search fields, a row is found by what it shows.
        let found = older.scoped(search: SidebarSearch("o/r#3"), showsArchived: false, showsInbox: true, sort: sort)
        #expect(found.sections.flatMap(\.items).map(\.key) == ["r3"] && found.inbox.isEmpty)
    }

    @Test func notificationReasonsRoundTripAndOpeningClearsThem() throws {
        var item = Self.row(1, [.unread], notified: true)
        item.notifications = ["Review requested", "Mentioned"]
        item.event = .init(url: URL(string: "https://github.com/o/r/pull/1#issuecomment-1")!, at: Self.date)
        #expect(try JSONDecoder().decode(RemoteIndex.Item.self, from: JSONEncoder().encode(item)) == item)
        item.markRead()
        #expect(item.notifications.isEmpty && !item.notified && item.event == nil)
        var entry = Self.thread("t", unread: true)
        entry.reason = "Review requested"
        #expect(try JSONDecoder().decode(RemoteIndex.InboxEntry.self, from: JSONEncoder().encode(entry)) == entry)
    }

    @Test func t3ThreadsReachThePhoneAndAnOlderMacHasNone() throws {
        let thread = T3Thread(environmentId: "env", threadId: "mcp:a")
        var item = Self.row(1, [])
        item.actionThread = .init(action: "Fix CI", thread: thread)
        #expect(try SyncCoding.decoder.decode(RemoteIndex.Item.self, from: SyncCoding.encoder.encode(item)) == item)
        var review = RemoteReview(key: "k", headSha: nil, diff: nil, header: nil, timeline: nil)
        review.thread = thread
        #expect(try SyncCoding.decoder.decode(RemoteReview.self, from: SyncCoding.encoder.encode(review)) == review)
        let older = Data(#"{"key":"k","diffOmitted":false}"#.utf8)
        #expect(try SyncCoding.decoder.decode(RemoteReview.self, from: older).thread == nil)
    }

    @Test func thePhoneSwitchesBetweenTheWholeDiffAndTheOneSinceTheLastReview() throws {
        var review = RemoteReview(
            key: "k", headSha: "abc", diff: .object(["patch": .string("whole"), "comments": .array([.string("c")])]), header: nil, timeline: nil)
        // From an older Mac, or with nothing new: the one diff there is, and nothing to switch.
        #expect(!review.canToggleSinceLastReview && !review.showsSinceLastReview(picked: true))
        #expect(review.diff(sinceLastReview: true) == review.diff)

        review.sinceLastReview = .object(["patch": .string("since")])
        #expect(try SyncCoding.decoder.decode(RemoteReview.self, from: SyncCoding.encoder.encode(review)) == review)
        #expect(review.canToggleSinceLastReview)
        #expect(review.showsSinceLastReview(picked: true) && !review.showsSinceLastReview(picked: false))
        #expect(review.diff(sinceLastReview: true) == .object(["patch": .string("since"), "comments": .array([.string("c")])]))
        #expect(review.diff(sinceLastReview: false)?["patch"] == .string("whole"))

        // Too big to send whole: only the smaller one is left.
        review.diffOmitted = true
        #expect(!review.canToggleSinceLastReview && review.showsSinceLastReview(picked: false))
    }

    @Test func statusesRoundTripAndUnknownOnesAreSkipped() throws {
        var item = Self.row(1, [.unread, .claudeReplied])
        item.unreadReplies = 2
        item.isWaiting = true
        let decoded = try JSONDecoder().decode(RemoteIndex.Item.self, from: JSONEncoder().encode(item))
        #expect(decoded == item && decoded.isUnread)
        item.statusNames.append("fromANewerMac")
        let newer = try JSONDecoder().decode(RemoteIndex.Item.self, from: JSONEncoder().encode(item))
        #expect(newer.statuses == [.unread, .claudeReplied])
    }

    @Test func aFilterKeepsMatchingAndNotifiedRowsAndDropsEmptySections() {
        let needsMe = Self.index.filtered(by: SidebarFilter(statuses: SidebarStatus.needsMe))
        #expect(needsMe.sections.map(\.title) == ["A"])
        #expect(needsMe.sections[0].items.map(\.key) == ["r1", "r2", "r3"])
        // Only Unread narrows the inbox, keeping threads with unread replies from Claude.
        #expect(needsMe.inbox.count == 3)
        let unread = Self.index.filtered(by: SidebarFilter(statuses: [.unread]))
        #expect(unread.sections[0].items.map(\.key) == ["r2", "r3"])
        #expect(unread.inbox.map(\.id) == ["unread", "replied"])
        #expect(Self.index.filtered(by: SidebarFilter(statuses: [])) == Self.index)
    }

    @Test func needsMeAndNowListTheProjectsWithNothingLeft() throws {
        var index = Self.index
        var done = RemoteIndex.Section(title: "Done", items: [], lastActivity: Self.date)
        done.isDone = true
        index.sections += [done, .init(title: "Empty", items: [], lastActivity: Self.date)]
        index = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(index))
        func titles(_ filter: SidebarFilter) -> Set<String> { Set(index.filtered(by: filter).sections.map(\.title)) }
        #expect(titles(FilterPreset.needsMeNow.filter) == ["A", "Done"])
        #expect(titles(FilterPreset.needsMe.filter) == ["A", "Done"] && titles(FilterPreset.unread.filter) == ["A"])
        #expect(!titles(SidebarFilter(statuses: SidebarStatus.needsMeNow, priorities: [.high])).contains("Done"))
    }

    @Test func prioritiesCombineWithStatusesAndKeepNotifications() throws {
        var index = Self.index
        index.sections[0].items[0].priority = .high
        index.sections[0].items[2].priority = .critical
        index.sections[1].items[0].priority = .critical
        let copy = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(index))
        let critical = copy.filtered(by: SidebarFilter(priorities: [.critical]))
        #expect(critical.sections.flatMap(\.items).map(\.key) == ["r2", "r3", "r4"])
        let combined = SidebarFilter(statuses: [.myTurn, .ciFailing], priorities: [.critical, .high])
        let sorted = copy.filtered(by: combined, sort: .priority)
        #expect(sorted.sections.map(\.title) == ["A"])
        #expect(sorted.sections[0].items.map(\.key) == ["r3", "r1", "r2"])
    }

    @Test func priorityOrdersProjectsAndLeavesLooseReviewsLast() {
        var index = Self.index
        index.sections[0].lastActivity = Self.date
        index.sections[1].lastActivity = Self.date.addingTimeInterval(-10)
        index.sections[1].items[0].priority = .high
        var loose = Self.row(5, [])
        loose.priority = .critical
        index.sections.append(.init(title: "Reviews", items: [loose]))
        let sorted = index.filtered(by: SidebarFilter(), sort: .priority)
        #expect(sorted.sections.map(\.title) == ["B", "A", "Reviews"])
        #expect(sorted.filtered(by: SidebarFilter(), sort: .newest).sections.map(\.title) == ["A", "B", "Reviews"])
    }

    @Test func waitingRowsGoAfterTheActionableOnes() {
        var waiting = Self.row(5, [.awaitingReview])
        waiting.isWaiting = true
        let section = RemoteIndex.Section(title: "A", items: [waiting, Self.row(6, [.ciFailing])])
        let rows = section.rows(for: SidebarFilter())
        #expect(rows.visible.map(\.key) == ["r6"] && rows.waiting.map(\.key) == ["r5"])
    }

    @Test func awaitingReviewFoldsUnlessRequestedOrTheMacFlagsItForAttention() {
        var waiting = Self.row(1, [.awaitingReview])
        waiting.isWaiting = true
        let needsReviewer = Self.row(2, [.awaitingReview, .myTurn])
        let section = RemoteIndex.Section(title: "A", items: [waiting, needsReviewer])
        let all = section.rows(for: SidebarFilter())
        #expect(all.waiting == [waiting] && all.visible == [needsReviewer])
        let requested = section.rows(for: SidebarFilter(statuses: [.awaitingReview]))
        #expect(requested.waiting.isEmpty && requested.visible == section.items)
    }

    /// As the Mac will publish it, so the list doesn't change again when its index comes.
    @Test func aProjectSnoozedHereFoldsAtOnce() {
        var section = RemoteIndex.Section(title: "A", items: [Self.row(1, [.ciFailing, .unread])], lastActivity: .now)
        (section.projectID, section.isSnoozed) = ("a", false)
        let index = RemoteIndex(generatedAt: .now, macName: "Mac", sections: [section], inbox: [])
        let snoozed = index.snoozing(project: "a", until: .distantFuture)
        #expect(snoozed.sections[0].items[0].statuses == [.snoozed, .unread] && snoozed.sections[0].snoozedUntil == .distantFuture)
        #expect(snoozed.folded(SidebarFilter(), searching: false).projects.snoozed.map(\.id) == ["project:a"])
        #expect(snoozed.folded(SidebarFilter(), searching: true).projects.snoozed.isEmpty)
        #expect(snoozed.snoozing(project: "a", until: nil).folded(SidebarFilter(), searching: false).projects.listed.map(\.id) == ["project:a"])
        #expect(index.snoozing(project: "b", until: .distantFuture) == index)
    }

    @Test func aTrialDiscardedHereLeavesItsGroupAndSectionAtOnce() {
        var project = RemoteIndex.Section(title: "A", items: [Self.row(1, []), Self.row(2, [])], lastActivity: .now)
        project.projectID = "a"
        project.groups = [.init(group: ReviewGroup(id: UUID(), name: "G", members: ["r1", "r2"]), progress: nil)]
        let loose = RemoteIndex.Section(title: "Reviews", items: [Self.row(3, [])])
        let index = RemoteIndex(generatedAt: Self.date, macName: "Mac", sections: [project, loose], inbox: [])
        let one = index.discarding("r1")
        #expect(one.sections[0].items.map(\.key) == ["r2"] && one.sections[0].groups == [] && one.sections[1] == loose)
        // An empty project stays listed; the loose reviews' section doesn't, as on the Mac.
        #expect(one.discarding("r2").discarding("r3").sections.map(\.title) == ["A"])
        #expect(index.discarding("gone") == index)
    }

    @Test func snoozesStaySeparateUntilExplicitlyRequested() {
        var snoozed = Self.row(1, [.snoozed, .unread], notified: true)
        snoozed.isSnoozed = true
        snoozed.isWaiting = true
        snoozed.priority = .critical
        var waiting = Self.row(2, [.waitingOnClaude])
        waiting.isWaiting = true
        waiting.priority = .critical
        let section = RemoteIndex.Section(title: "A", items: [snoozed, waiting])
        let all = section.rows(for: SidebarFilter())
        #expect(all.visible.isEmpty && all.waiting == [waiting] && all.snoozed == [snoozed])
        let critical = section.rows(for: SidebarFilter(priorities: [.critical]))
        #expect(critical.visible.isEmpty && critical.waiting == [waiting] && critical.snoozed == [snoozed])
        let claude = SidebarFilter(statuses: [.waitingOnClaude], priorities: [.critical])
        #expect(section.rows(for: claude).visible == [waiting])
        let explicit = SidebarFilter(statuses: [.snoozed], priorities: [.critical])
        var index = Self.index
        index.sections = [section]
        let matches = index.filtered(by: explicit).sections[0].rows(for: explicit)
        #expect(matches.visible == [snoozed] && matches.snoozed.isEmpty)
    }

    @Test func openingAReviewOnThePhoneClearsItsUnreadMarksAndThreads() throws {
        var index = Self.index
        index.sections[0].items[2].unreadReplies = 3
        index.sections[0].items[2].backFromSnooze = true
        index.inbox[1].reviewKey = "r3"
        #expect(index.hasUnread(key: "r3") && index.hasUnread(key: "r2") && !index.hasUnread(key: "r1"))
        let read = index.markingRead(["r3"])
        let row = try #require(read.item(key: "r3"))
        #expect(!row.isUnread && row.unreadReplies == 0 && !row.backFromSnooze && row.statuses == [.myTurn])
        #expect(!read.inbox[1].isUnread && !read.hasUnread(key: "r3"))
        // Other rows keep theirs.
        #expect(read.hasUnread(key: "r2") && read.item(key: "r2") == index.item(key: "r2"))
    }

    @Test func countsRowsAndUnreadThreads() {
        #expect(Self.index.counts[.unread] == 3)
        #expect(Self.index.counts.byStatus[.snoozed] == 1)
        #expect(Self.index.counts[.needsMe] == 2 && Self.index.counts[.all] == nil)
    }

    @Test func inboxPinsActiveThreadsAndSearchIncludesReadOnes() throws {
        var index = Self.index
        var active = Self.thread("active", unread: false)
        active.claudeActive = true
        index.inbox.append(active)
        let copy = try JSONDecoder().decode(RemoteIndex.self, from: JSONEncoder().encode(index))
        let rows = copy.inboxRows(searching: false)
        #expect(rows.shown.map(\.id) == ["active", "unread", "replied"])
        #expect(rows.read.map(\.id) == ["read"])
        #expect(copy.inboxRows(searching: true).shown == index.inbox)
        let hidden = copy.scoped(search: SidebarSearch(""), showsArchived: false, showsInbox: false, sort: .newest)
        #expect(hidden.inbox.isEmpty && hidden.counts[.unread] == 1)
    }

    @Test func filterIndicatorShowsOnlyCustomChoices() {
        #expect(FilterPreset.needsMe.filter.customChoices.isEmpty)
        let filter = SidebarFilter(statuses: SidebarStatus.needsMe, priorities: [.critical])
        #expect(filter.customChoices == [.priority(.critical)])
        #expect(SidebarFilter(statuses: [.draft], priorities: [.low]).customChoices == [.status(.draft), .priority(.low)])
    }

    private struct Thread: Identifiable, Equatable {
        var id: Int
    }

    @Test func issueDocumentBudgetPrefersUnreadThreads() {
        let threads = (0..<200).map(Thread.init)
        let few = RemotePublisher.issueDocumentCandidates(threads, unread: [150, 3])
        #expect(few.count == RemotePublisher.issueDocumentLimit && few.contains(Thread(id: 150)))
        #expect(few.map(\.id) == few.map(\.id).sorted())
        let many = RemotePublisher.issueDocumentCandidates(threads, unread: Set(40..<190))
        #expect(many.count == RemotePublisher.unreadIssueDocumentLimit)
        #expect(many.first?.id == 40 && many.last?.id == 139)
    }
}
