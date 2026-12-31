import Foundation
import Testing
@testable import LGTMApp

/// How the main window's selection moves as rows come and go.
@MainActor
struct ReviewNavigationTests {
    private let store: AppStore
    private let hub: ReviewHub
    private var navigation: ReviewNavigation { hub.navigation }

    /// Three PRs, newest first.
    init() throws {
        store = AppStore(db: try TestDatabase.make())
        hub = ReviewHub(store: store)
        store.remotePRs = (1...3).map(pr)
        navigation.sidebarOrder = navigation.targets
    }

    private func pr(_ number: Int) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!, headRef: "b\(number)",
            isDraft: false, section: .ciFailing, updatedAt: TestDatabase.date.addingTimeInterval(-Double(number)))
    }

    private func target(_ number: Int) -> ReviewTarget { .pullRequest(PullRequestRef(repo: "o/r", number: number)) }

    // MARK: - Links and History

    @Test func aLinkToAReviewNotListedYetSelectsItOnceItIs() {
        navigation.selection = target(1)
        navigation.open(.review(target(9)))
        hub.reviewsChanged()
        #expect(navigation.selection == target(1))
        store.remotePRs.append(pr(9))
        hub.reviewsChanged()
        #expect(navigation.selection == target(9))
        // Only once: later changes leave the user where they went.
        navigation.selection = target(2)
        hub.reviewsChanged()
        #expect(navigation.selection == target(2))
    }

    @Test func aLinkToAListedReviewReplacesTheOneStillWaiting() {
        navigation.open(.review(target(9)))
        navigation.open(.review(target(2)))
        #expect(navigation.selection == target(2))
        store.remotePRs.append(pr(9))
        hub.reviewsChanged()
        #expect(navigation.selection == target(2))
    }

    @Test func aReviewOpenedFromHistoryStaysUntilAnotherIsPicked() {
        let merged = target(8)
        navigation.visit(merged)
        let model = hub.model(for: merged)
        store.remotePRs.append(pr(9))
        hub.reviewsChanged()
        #expect(navigation.selection == merged && hub.model(for: merged) === model)
        navigation.selection = target(1)
        hub.reviewsChanged()
        #expect(navigation.selection == target(1) && !navigation.selectable().contains(merged))
        #expect(hub.model(for: merged) !== model)
    }

    // MARK: - Rows that leave

    @Test func aFinishedReviewHandsTheSelectionToItsNeighbourOnlyIfItWasSelected() {
        navigation.selection = target(1)
        hub.finished(target(3))
        #expect(navigation.selection == target(1))
        navigation.selection = target(2)
        hub.finished(target(2))
        #expect(navigation.selection == target(3))
        // Nothing below the last one, so the one above.
        hub.finished(target(3))
        #expect(navigation.selection == target(2))
        store.remotePRs = [pr(2)]
        hub.finished(target(2))
        #expect(navigation.selectedItems.isEmpty)
    }

    @Test func onlyTheRowsThatLeftDropOutOfASelection() {
        navigation.selectedItems = [.review(target(1)), .review(target(2)), .project("gone"), .group(UUID())]
        store.remotePRs.removeAll { $0.number == 1 }
        hub.reviewsChanged()
        #expect(navigation.selectedItems == [.review(target(2))])
    }

    @Test func aSelectedThreadWhosePRGetsARowSelectsThatRow() {
        store.inbox = [4, 5].map { (number: Int) in
            InboxItem(
                id: "t\(number)", reason: "author", kind: .pullRequest, title: "T", repo: "o/r", number: number,
                url: URL(string: "https://github.com/o/r/pull/\(number)")!, updatedAt: TestDatabase.date, unread: true)
        }
        navigation.openInbox("t4")
        store.remotePRs.append(pr(4))
        hub.reviewsChanged()
        #expect(navigation.selectedItems == [.review(target(4))])
    }

    // MARK: - Next and Previous Review

    @Test(arguments: [
        (from: nil, offset: 1, to: 1), (from: nil, offset: -1, to: 3), (from: 2, offset: 1, to: 3), (from: 2, offset: -1, to: 1),
        (from: 3, offset: 1, to: 3), (from: 1, offset: -1, to: 1), (from: 8, offset: 1, to: 1), (from: 8, offset: -1, to: 3),
    ] as [(from: Int?, offset: Int, to: Int)])
    func steppingStopsAtTheEndsAndEntersFromTheSideItComesFrom(from: Int?, offset: Int, to: Int) {
        navigation.selection = from.map(target)
        navigation.selectReview(offset: offset)
        #expect(navigation.selection == target(to))
    }
}
