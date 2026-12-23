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
        myTurn.myTurn = true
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
