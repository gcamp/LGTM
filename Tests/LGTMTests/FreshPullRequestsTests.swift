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

    @Test func unprotectedBranchTakesItsDecisionFromTheLatestReviews() {
        #expect(GitHubClient.reviewDecision(nil, latestOpinions: ["APPROVED"]) == "APPROVED")
        #expect(GitHubClient.reviewDecision(nil, latestOpinions: ["APPROVED", "CHANGES_REQUESTED"]) == "CHANGES_REQUESTED")
        #expect(GitHubClient.reviewDecision(nil, latestOpinions: []) == nil)
        #expect(GitHubClient.reviewDecision("REVIEW_REQUIRED", latestOpinions: ["APPROVED"]) == "REVIEW_REQUIRED")
        #expect(GitHubClient.classify(
            isDraft: false, reviewDecision: GitHubClient.reviewDecision(nil, latestOpinions: ["APPROVED"]), checks: "SUCCESS")
            == .readyToMerge)
    }

    @MainActor @Test func markingReadyShowsInTheListUntilSearchCatchesUp() throws {
        let store = AppStore(db: try TestDatabase.make())
        store.remotePRs = [draft(updatedAt: polled)]
        store.noteConversation(ready(updatedAt: polled.addingTimeInterval(60)), for: .pullRequest(PullRequestRef(repo: "o/r", number: 1)))
        #expect(store.remotePRs[0].section == .awaitingReview && !store.remotePRs[0].isDraft)

        // A poll search hasn't caught up with keeps the newer state; one that has replaces it.
        let stale = store.overlayingFreshConversations([draft(updatedAt: polled)])
        #expect(stale[0].section == .awaitingReview)
        var redrafted = draft(updatedAt: polled.addingTimeInterval(120))
        #expect(store.overlayingFreshConversations([redrafted])[0].section == .draft)
        redrafted.updatedAt = polled
        #expect(store.overlayingFreshConversations([redrafted])[0].section == .draft)
    }

    @MainActor @Test func aCopyOlderThanThePollDoesNotBringBackADismissedApproval() throws {
        let store = AppStore(db: try TestDatabase.make())
        let target = ReviewTarget.pullRequest(PullRequestRef(repo: "o/r", number: 1))
        var pr = draft(updatedAt: polled.addingTimeInterval(60))
        pr.isDraft = false
        pr.section = .awaitingReview
        store.remotePRs = [pr]
        var approved = ready(updatedAt: polled)
        approved.reviewDecision = "APPROVED"
        // Commenting shows the comment on the copy at hand, fetched before a push dismissed the approval.
        store.noteConversation(approved.applying(.comment(subjectId: "s", body: "Updated")), for: target)
        #expect(store.remotePRs[0].section == .awaitingReview)
        #expect(store.overlayingFreshConversations([pr])[0].section == .awaitingReview)
        // Converting to draft from that copy still shows at once, and one as new as the poll counts in full.
        store.noteConversation(approved.applying(.convertToDraft(pullRequestId: "s")), for: target)
        #expect(store.remotePRs[0].section == .draft)
        approved.updatedAt = pr.updatedAt
        store.noteConversation(approved, for: target)
        #expect(store.remotePRs[0].section == .readyToMerge)
    }

    @MainActor @Test func publishedPRIsListedUntilSearchReportsItReady() throws {
        let store = AppStore(db: try TestDatabase.make())
        let context = ReviewContext.forTrial(LocalTrial(
            id: "t", repoPath: "/r", worktreePath: "/r", branch: "feature", baseRef: "origin/main", title: "Title", body: "",
            createdAt: polled))
        let pr = try #require(RemotePR.published(at: URL(string: "https://github.com/O/R/pull/7")!, context: context, listed: nil))
        #expect(pr.repo == "O/R" && pr.number == 7 && pr.headRef == "feature" && pr.section == .awaitingReview)
        store.notePublished(pr)
        #expect(store.remotePRs.map(\.id) == ["o/r#7"])

        // Missing from search, or still a draft there, the published PR stands in; once search has it ready, it's dropped.
        #expect(store.overlayingPublished([]).map(\.id) == ["o/r#7"])
        var polledDraft = pr
        polledDraft.isDraft = true
        polledDraft.section = .draft
        #expect(store.overlayingPublished([polledDraft])[0].section == .awaitingReview)
        #expect(store.overlayingPublished([pr]).count == 1)
        #expect(store.overlayingPublished([]).isEmpty)
    }
}
