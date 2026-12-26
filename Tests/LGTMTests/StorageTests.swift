import Foundation
import Testing
@testable import LGTMApp

struct ReviewStorageTests {
    private let target = ReviewTarget.pullRequest(PullRequestRef(repo: "Acme/infra", number: 7))

    private func draft() -> ReviewDraft {
        let comment = ReviewComment(
            id: "x", path: "a.swift", startKey: "n1", endKey: "n2", newStart: 1, newEnd: 2, lines: ["+a", "+b"], text: "Why?",
            shortId: "c1", sentAt: TestDatabase.date)
        let delivery = DeliveryRecord(
            route: .background, at: TestDatabase.date, sessionName: "s", sessionId: "id",
            run: BackgroundRun(jobId: "j", sessionId: "id", directory: "/r", resumed: false), failure: nil, replyCountAtSend: 0)
        return ReviewDraft(
            comments: [comment], overallComment: "Overall", followUps: [FollowUp(id: "f", commentId: "c1", text: "And?", createdAt: TestDatabase.date)],
            nextCommentNumber: 2, delivery: delivery, lastSentMessage: "Review from LGTM…", lastSentAt: TestDatabase.date)
    }

    @Test func draftsRoundTripAndKeepRepliesAcrossSaves() throws {
        let db = try TestDatabase.make()
        #expect(ReviewDraft.load(for: target, in: db) == ReviewDraft())
        var review = draft()
        try review.save(for: target, in: db)
        #expect(ReviewDraft.load(for: target, in: db) == review)
        try ReplyRecords.add(to: target.storageKey, comment: "c1", body: "Because.", in: db)
        review.overallComment = ""
        try review.save(for: target, in: db)
        #expect(try ReplyRecords.all(in: db).count == 1)
        ReviewDraft.delete(for: target, in: db)
        #expect(try ReplyRecords.all(in: db).isEmpty)
    }

    @Test func pullRequestStateIgnoresTheRepoCase() throws {
        let db = try TestDatabase.make()
        let state = PullRequestState(reviewedHead: "abc", title: nil, body: "B", conversationSeenAt: TestDatabase.date, reviewers: ["a"], notes: "N",
            sessionId: "s", threadId: "mcp:a")
        try state.save(repo: "Acme/infra", number: 1, in: db)
        #expect(PullRequestState.load(repo: "acme/infra", number: 1, in: db) == state)
        PullRequestState.forgetDraft(repo: "Acme/infra", number: 1, in: db)
        #expect(PullRequestState.load(repo: "Acme/infra", number: 1, in: db) == PullRequestState(notes: "N", sessionId: "s", threadId: "mcp:a"))
        PullRequestState.delete(repo: "Acme/infra", number: 1, in: db)
        #expect(PullRequestState.load(repo: "Acme/infra", number: 1, in: db) == PullRequestState())
    }
}

struct AppStateStorageTests {
    @Test func handledMarksRoundTrip() throws {
        let db = try TestDatabase.make()
        let records = [
            "o/r#1": HandledRecord(reviewSubmittedAt: TestDatabase.date, headOid: "abc", handledAt: TestDatabase.date),
            "o/r#2": HandledRecord(reviewSubmittedAt: nil, headOid: nil, handledAt: TestDatabase.date),
        ]
        HandledReviews.save(records, in: db)
        #expect(HandledReviews.load(in: db) == records)
    }

    @Test func quickActionRunsKeepTheirOrder() throws {
        let db = try TestDatabase.make()
        let first = QuickActionRun(
            jobId: "b", sessionId: "s", action: .fixCI, target: .pullRequest(PullRequestRef(repo: "o/r", number: 1)), title: "Fix",
            url: URL(string: "https://github.com/o/r/pull/1"), directory: "/r", sessionDirectory: "/r", projectId: "p",
            startedAt: TestDatabase.date, phase: .finished, finishedAt: TestDatabase.date, dismissed: true)
        let second = QuickActionRun(
            jobId: "a", sessionId: nil, action: .custom, target: .trial("t"), title: "Custom", url: nil, directory: "/t",
            sessionDirectory: nil, projectId: nil, startedAt: TestDatabase.date, phase: .working, finishedAt: nil, dismissed: nil)
        var several = second
        several.jobId = "c"
        several.action = .smartDeploy
        several.alsoTargets = [.pullRequest(PullRequestRef(repo: "o/r", number: 2))]
        QuickActionRuns.save([first, second, several], in: db)
        #expect(QuickActionRuns.load(in: db) == [first, second, several])
    }

    @Test func repoPathsAndDismissalsRoundTrip() throws {
        let db = try TestDatabase.make()
        try db.execute("INSERT INTO repo_paths (repo, path) VALUES ('o/r', '/Dev/r')")
        #expect(RepoLocator.cachedPaths(in: db) == ["o/r": "/Dev/r"])
        try db.execute("INSERT INTO dismissed_suggestions (session_id) VALUES ('s')")
        #expect(ProjectStore.loadDismissed(in: db) == ["s"])
    }
}

@MainActor
struct ChangeReloadTests {
    @Test func openingAReviewMarksOnlyItsLoadedRepliesRead() throws {
        let db = try TestDatabase.make()
        let target = ReviewTarget.trial("one")
        let other = ReviewTarget.trial("two")
        for review in [target, other] {
            try ReviewDraft().save(for: review, in: db)
            try ReplyRecords.add(to: review.storageKey, comment: nil, body: "First", in: db)
        }
        let store = ReplyStore(db: db)
        store.start()
        #expect(store.unreadCount(for: target) == 1)
        try ReplyRecords.add(to: target.storageKey, comment: nil, body: "Not loaded yet", in: db)
        try store.markRead(target)
        #expect(store.unreadCount(for: target) == 0)
        #expect(store.unreadCount(for: other) == 1)
        store.reload()
        #expect(store.unreadCount(for: target) == 1)
        try store.markRead(target)
        let reopened = ReplyStore(db: db)
        reopened.start()
        #expect(reopened.unreadCount(for: target) == 0)
        #expect(reopened.replies(for: target).count == 2)
        #expect(reopened.unreadCount(for: other) == 1)
    }

    @Test @MainActor func clickingASelectedRowAgainReadsWhatArrivedMeanwhile() throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        let target = ReviewTarget.trial("one")
        try ReviewDraft().save(for: target, in: db)
        let inbox = InboxPoller(store: store)
        for reply in ["First", "Second"] {
            try ReplyRecords.add(to: target.storageKey, comment: nil, body: reply, in: db)
            store.replyStore.reload()
            #expect(store.replyStore.unreadCount(for: target) == 1)
            inbox.markRead(SidebarSelection.review(target))
            #expect(store.replyStore.unreadCount(for: target) == 0)
        }
    }

    @Test func upgradeKeepsOnlyPreviouslyVisibleReplyNotifications() throws {
        let db = try TestDatabase.make()
        for dismissed in [true, false] {
            let target = ReviewTarget.trial(String(dismissed))
            let delivery = DeliveryRecord(route: .live, at: .now, replyCountAtSend: 1, dismissed: dismissed)
            try ReviewDraft(delivery: delivery).save(for: target, in: db)
            for body in ["Before send", "New", "Newest"] {
                try ReplyRecords.add(to: target.storageKey, comment: nil, body: body, in: db)
            }
        }
        try db.executeScript("DROP TABLE reply_reads; ALTER TABLE quick_action_runs DROP COLUMN also_targets; ALTER TABLE trials DROP COLUMN priority; ALTER TABLE trials DROP COLUMN notes; ALTER TABLE pull_requests DROP COLUMN notes; ALTER TABLE trials DROP COLUMN thread_id; ALTER TABLE pull_requests DROP COLUMN thread_id; ALTER TABLE pull_requests DROP COLUMN session_id; PRAGMA user_version = 9")
        let store = ReplyStore(db: try Database(path: db.path))
        store.start()
        #expect(store.unreadCount(for: .trial("true")) == 0)
        #expect(store.unreadCount(for: .trial("false")) == 2)
    }

    @Test func replyStoreReportsOnlyRepliesWrittenSinceItsLastRead() throws {
        let db = try TestDatabase.make()
        let target = ReviewTarget.trial("t")
        try ReviewDraft().save(for: target, in: db)
        try ReplyRecords.add(to: target.storageKey, comment: nil, body: "Old", in: db)
        let store = ReplyStore(db: db)
        var arrived: [String] = []
        store.onNewReplies = { _, replies in arrived += replies.map(\.body) }
        store.start()
        #expect(store.replies(for: target).map(\.body) == ["Old"] && arrived.isEmpty)
        try ReplyRecords.add(to: target.storageKey, comment: nil, body: "New", in: db)
        store.reload()
        store.reload()
        #expect(arrived == ["New"])
        #expect(store.replies(for: target).map(\.body) == ["Old", "New"])
    }

    // What the CLI does in another process: write, then post the notification the app listens for.
    @Test func aWriteFromAnotherConnectionReloadsTheStores() async throws {
        let name = "me.gcamp.lgtm.test.\(UUID().uuidString)"
        let appDB = try TestDatabase.make()
        let cliDB = try Database(path: appDB.path, changeNotification: name)
        let target = ReviewTarget.trial("t")
        try ReviewDraft().save(for: target, in: appDB)
        let replies = ReplyStore(db: appDB)
        replies.start()
        var arrived: [String] = []
        replies.onNewReplies = { _, list in arrived += list.map(\.body) }
        let observer = StoreChangeObserver(reloads: [replies.reload])
        observer.start(name: name)

        try ReplyRecords.add(to: target.storageKey, comment: nil, body: "From the CLI", in: cliDB)
        let deadline = Date.now.addingTimeInterval(5)
        while arrived.isEmpty && Date.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(arrived == ["From the CLI"])
        withExtendedLifetime(observer) {}
    }
}

struct RefFilesTests {
    /// Loose and packed branches are found without git; a deleted one, or a prefix of another, is left to git.
    @Test func findsLooseAndPackedBranches() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-refs-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: repo) }
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [
            ["git", "init", "-q", "-b", "main"], ["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"],
            ["git", "branch", "packed/one"], ["git", "branch", "gone"], ["git", "pack-refs", "--all"], ["git", "branch", "-D", "gone"],
            ["git", "branch", "loose/two"],
        ] {
            try await Shell.run(args, in: repo)
        }
        var refs = RefFiles()
        let found = ["packed/one", "loose/two", "main", "gone", "loose"].filter { refs.contains($0, in: repo) }
        #expect(found == ["packed/one", "loose/two", "main"])
        let inMissingRepo = refs.contains("main", in: repo + "/missing")
        #expect(!inMissingRepo)
    }
}
