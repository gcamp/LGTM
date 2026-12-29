import Foundation
import Testing
@testable import LGTMApp

struct BadgeCountTests {
    @MainActor @Test func countsWhatTheFilterPresetsShow() throws {
        let store = AppStore(db: try TestDatabase.make())
        let hub = ReviewHub(store: store)
        var handled = pr(.changesRequested, 3)
        handled.handled = true
        var myTurn = pr(.awaitingReview, 5)
        myTurn.myTurnReason = .marked
        var unasked = pr(.awaitingReview, 6)
        unasked.hasNoReviewers = true
        store.localTrials = [trial("a", reviewedHead: nil)]
        store.remotePRs = [
            pr(.ciFailing, 1), pr(.changesRequested, 2), handled, pr(.readyToMerge, 4), myTurn, unasked, pr(.awaitingReview, 7),
            pr(.draft, 8),
        ]
        // CI failing, changes requested, approved, marked and unasked; Needs Me adds the trial and the draft.
        #expect(hub.badgeCount(inbox: .unread, rows: .needsMeNow) == 5)
        #expect(hub.badgeCount(inbox: .unread, rows: .needsMe) == 7)
        #expect(hub.badgeCount(inbox: .unread, rows: .nothing) == 0)
    }

    @MainActor @Test func aSentReviewCountsOnceClaudeCommits() throws {
        let store = AppStore(db: try TestDatabase.make())
        let hub = ReviewHub(store: store)
        store.localTrials = [trial("b", reviewedHead: "head")]
        #expect(hub.badgeCount(inbox: .nothing, rows: .needsMe) == 0)
        hub.noteTip("newer", for: .trial("b"))
        #expect(hub.badgeCount(inbox: .nothing, rows: .needsMe) == 1)
        #expect(hub.badgeCount(inbox: .nothing, rows: .needsMeNow) == 0)
    }

    @MainActor @Test func looksUpTrialsAndPRsAsTheListsChange() throws {
        let store = AppStore(db: try TestDatabase.make())
        store.localTrials = [trial("a", reviewedHead: nil), trial("b", reviewedHead: nil)]
        store.remotePRs = [pr(.draft, 1), pr(.draft, 2)]
        #expect(store.trial("b")?.id == "b" && store.trial(.trial("a"))?.id == "a" && store.trial("c") == nil)
        #expect(store.listedPR(pr(.draft, 2).target)?.number == 2)
        store.localTrials[1].title = "renamed"
        #expect(store.trial("b")?.title == "renamed")
        store.localTrials.removeFirst()
        store.remotePRs.removeFirst()
        #expect(store.trial("a") == nil && store.trial("b")?.title == "renamed")
        #expect(store.listedPR(pr(.draft, 1).target) == nil && store.listedPR(pr(.draft, 2).target)?.number == 2)
    }

    @Test func readsEveryReviewedHeadAtOnce() throws {
        let db = try TestDatabase.make()
        try PullRequestState(reviewedHead: "abc").save(repo: "O/r", number: 1, in: db)
        try PullRequestState(title: "Edited").save(repo: "o/r", number: 2, in: db)
        #expect(PullRequestState.reviewedHeads(in: db) == [PullRequestRef(repo: "o/r", number: 1): "abc"])
    }

    private func trial(_ id: String, reviewedHead: String?) -> LocalTrial {
        var trial = LocalTrial(
            id: id, repoPath: "/r", worktreePath: "/r", branch: id, baseRef: "origin/main", title: id, body: "", createdAt: .now)
        trial.reviewedHead = reviewedHead
        return trial
    }

    private func pr(_ section: PRSection, _ number: Int) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b\(number)", isDraft: section == .draft, section: section, updatedAt: .now)
    }
}
