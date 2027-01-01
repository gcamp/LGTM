import Foundation
import Testing
@testable import LGTMApp

/// A poll can report a review or CI finishing under the date the conversation already has.
@MainActor
struct ConversationStalenessTests {
    private let ref = PullRequestRef(repo: "o/r", number: 1)
    /// In the past, as a real PR: an update from after a load started would have it fetched again.
    private let opened = Date(timeIntervalSince1970: 1_700_000_000)

    private actor GitHub {
        var conversation: PRConversation
        var fetches = 0
        private var isHeld = false

        init(_ conversation: PRConversation) { self.conversation = conversation }

        func change(decision: String, checks: String) {
            conversation.reviewDecision = decision
            conversation.checksState = checks
        }

        func hold(_ held: Bool) { isHeld = held }

        func fetch() async throws -> PRConversation {
            fetches += 1
            let answer = conversation
            while isHeld { try await Task.sleep(for: .milliseconds(2)) }
            return answer
        }
    }

    private func pending() -> GitHub {
        var conversation = PRConversation(
            url: "https://github.com/o/r/pull/1", updatedAt: opened, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE")
        conversation.reviewDecision = "REVIEW_REQUIRED"
        conversation.checksState = "PENDING"
        return GitHub(conversation)
    }

    /// The PR as the poll lists it, still dated from when it was opened.
    private func polled(decision: String?, checks: String?, mergeable: String = "MERGEABLE") -> RemotePR {
        var pr = RemotePR(
            repo: "o/r", number: 1, title: "t", url: URL(string: "https://github.com/o/r/pull/1")!, headRef: "b",
            isDraft: false, section: .awaitingReview, updatedAt: opened)
        pr.applyStatus(isDraft: false, reviewDecision: decision, checks: checks, mergeable: mergeable, mergeStateStatus: nil)
        return pr
    }

    @Test func aStatusThatMovedWithoutTheDateMakesTheCopyStale() async {
        let github = pending()
        let model = ConversationModel { _ in try await github.fetch() }
        await model.load(ref)
        #expect(!model.isStale(comparedWith: polled(decision: "REVIEW_REQUIRED", checks: "PENDING")))
        #expect(model.isStale(comparedWith: polled(decision: "APPROVED", checks: "PENDING")))
        #expect(model.isStale(comparedWith: polled(decision: "REVIEW_REQUIRED", checks: "SUCCESS")))
        #expect(model.isStale(comparedWith: polled(decision: "REVIEW_REQUIRED", checks: "PENDING", mergeable: "CONFLICTING")))
        // A PR cached by a build that didn't keep the status says nothing about it.
        var unknown = polled(decision: "APPROVED", checks: "SUCCESS")
        unknown.status = nil
        #expect(!model.isStale(comparedWith: unknown))
    }

    @Test func openingAnApprovedReviewFetchesItForTheMacAndThePhone() async throws {
        let github = pending()
        let conversation = ConversationModel { _ in try await github.fetch() }
        await conversation.load(ref)
        await github.change(decision: "APPROVED", checks: "SUCCESS")
        let pr = polled(decision: "APPROVED", checks: "SUCCESS")
        #expect(pr.section == .readyToMerge)
        #expect(!conversation.isCurrent(asOf: pr.updatedAt, status: pr.status))
        await conversation.loadIfStale(ref, updatedAt: pr.updatedAt, status: pr.status)
        #expect(conversation.conversation?.reviewDecision == "APPROVED" && conversation.conversation?.checksState == "SUCCESS")

        let review = ReviewModel(target: .pullRequest(ref), conversation: conversation)
        let document = try #require(await RemotePublisher.document(model: review, header: nil, hidingWhitespace: false))
        let timeline = String(decoding: try JSONEncoder().encode(document.timeline), as: UTF8.self)
        #expect(timeline.contains(#""reviewDecision":"APPROVED""#))
    }

    @Test func aPollThatLagsBehindTheConversationFetchesItOnce() async {
        let github = pending()
        let model = ConversationModel { _ in try await github.fetch() }
        await model.load(ref)
        let lagging = polled(decision: "APPROVED", checks: "SUCCESS")
        for _ in 0..<3 { await model.loadIfStale(ref, updatedAt: lagging.updatedAt, status: lagging.status) }
        #expect(await github.fetches == 2)
        #expect(!model.isStale(comparedWith: lagging))
        // Any other fetch starts over: the status may since have come back for real.
        await model.reload()
        #expect(model.isStale(comparedWith: lagging))
    }

    @Test func aLoadThatStartedBeforeTheApprovalIsFollowedByAnother() async throws {
        let github = pending()
        let model = ConversationModel { _ in try await github.fetch() }
        await github.hold(true)
        let first = Task { await model.load(ref) }
        while await github.fetches == 0 { try await Task.sleep(for: .milliseconds(2)) }
        await github.change(decision: "APPROVED", checks: "SUCCESS")
        let pr = polled(decision: "APPROVED", checks: "SUCCESS")
        let waiting = (0..<2).map { _ in Task { await model.loadIfStale(ref, updatedAt: pr.updatedAt, status: pr.status) } }
        try await Task.sleep(for: .milliseconds(20))
        await github.hold(false)
        await first.value
        for task in waiting { await task.value }
        #expect(model.conversation?.reviewDecision == "APPROVED")
        #expect(await github.fetches == 2)
    }
}
