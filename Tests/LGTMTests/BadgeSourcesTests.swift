import Foundation
import Testing
@testable import LGTMApp

struct BadgeSourcesTests {
    @Test func roundTripsThroughStorage() {
        #expect(BadgeSources(rawValue: BadgeSources.standard.rawValue) == .standard)
        #expect(BadgeSources(rawValue: "ciFailing,bogus").enabled == [.ciFailing])
        #expect(BadgeSources(rawValue: "").enabled.isEmpty)
    }

    @Test func everySourceHasAToggle() {
        let shown = BadgeSource.inbox + BadgeSource.reviews + BadgeSource.pullRequests
        #expect(shown.count == BadgeSource.allCases.count && Set(shown) == Set(BadgeSource.allCases))
    }

    @MainActor @Test func countsEachPullRequestStateOnItsOwn() throws {
        let store = AppStore(db: try TestDatabase.make())
        let hub = ReviewHub(store: store)
        var handled = pr(.changesRequested, 3)
        handled.handled = true
        var myTurn = pr(.awaitingReview, 5)
        myTurn.myTurn = true
        var unasked = pr(.awaitingReview, 6)
        unasked.hasNoReviewers = true
        store.remotePRs = [
            pr(.ciFailing, 1), pr(.changesRequested, 2), handled, pr(.readyToMerge, 4), myTurn, unasked, pr(.awaitingReview, 7),
            pr(.draft, 8),
        ]
        let expected: [BadgeSource: Int] = [
            .ciFailing: 1, .changesRequested: 1, .readyToMerge: 1, .myTurn: 1, .noReviewers: 1, .awaitingReview: 2, .toReview: 1]
        for source in BadgeSource.allCases {
            #expect(hub.badgeCount(BadgeSources([source])) == expected[source] ?? 0, "\(source)")
        }
        #expect(hub.badgeCount(.standard) == store.attentionTargets.count)
        // The unasked PR is also awaiting review, and still counts once.
        #expect(hub.badgeCount(BadgeSources([.noReviewers, .awaitingReview])) == 2)
        #expect(hub.badgeCount(BadgeSources([])) == 0)
    }

    @MainActor @Test func aSentReviewWaitsOnClaude() throws {
        let store = AppStore(db: try TestDatabase.make())
        let hub = ReviewHub(store: store)
        store.localTrials = [trial("a", reviewedHead: nil), trial("b", reviewedHead: "head")]
        #expect(hub.badgeCount(BadgeSources([.toReview])) == 1)
        #expect(hub.badgeCount(BadgeSources([.waitingOnClaude])) == 1)
        hub.noteTip("newer", for: .trial("b"))
        #expect(hub.badgeCount(BadgeSources([.toReview])) == 2)
        #expect(hub.badgeCount(.standard) == 2)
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
