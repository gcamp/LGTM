import Foundation
import Testing
@testable import LGTMApp

struct FreshPullRequestsTests {
    private let polled = Date(timeIntervalSince1970: 1_800_000_000)

    private func draft(updatedAt: Date) -> RemotePR {
        RemotePR(repo: "o/r", number: 1, title: "t", url: URL(string: "https://github.com/o/r/pull/1")!, headRef: "b",
                 isDraft: true, section: .draft, updatedAt: updatedAt)
    }

    private func ready(updatedAt: Date) -> PRConversation {
        PRConversation(url: "u", updatedAt: updatedAt, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE")
    }

    @MainActor @Test func markingReadyShowsInTheListUntilSearchCatchesUp() throws {
        let store = AppStore(db: try TestDatabase.make())
        store.remotePRs = [draft(updatedAt: polled)]
        store.noteConversation(ready(updatedAt: polled.addingTimeInterval(60)), for: .pullRequest(repo: "o/r", number: 1))
        #expect(store.remotePRs[0].section == .awaitingReview && !store.remotePRs[0].isDraft)

        // A poll search hasn't caught up with keeps the newer state; one that has replaces it.
        let stale = store.overlayingFreshConversations([draft(updatedAt: polled)])
        #expect(stale[0].section == .awaitingReview)
        var redrafted = draft(updatedAt: polled.addingTimeInterval(120))
        #expect(store.overlayingFreshConversations([redrafted])[0].section == .draft)
        redrafted.updatedAt = polled
        #expect(store.overlayingFreshConversations([redrafted])[0].section == .draft)
    }
}
