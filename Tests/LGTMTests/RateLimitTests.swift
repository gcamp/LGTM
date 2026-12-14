import Foundation
import Testing
@testable import LGTMCore
@testable import LGTMApp

struct RateLimitTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let graphQLRefusal = Shell.Failure(
        command: "gh api graphql", status: 1, stderr: "gh: API rate limit already exceeded for user ID 129745.\n")

    @Test func commandsSpendTheirOwnBudget() {
        #expect(GitHubRateLimit.resources(of: ["gh", "api", "graphql", "-f", "query=x"]) == [.graphql])
        #expect(GitHubRateLimit.resources(of: ["gh", "api", "-i", "notifications?all=true"]) == [.core])
        #expect(GitHubRateLimit.resources(of: ["gh", "pr", "view", "1", "-R", "o/r"]) == [.graphql])
        #expect(GitHubRateLimit.resources(of: ["gh", "pr", "diff", "1", "-R", "o/r"]) == [.core])
        #expect(GitHubRateLimit.resources(of: ["gh", "auth", "status"]).isEmpty)
        #expect(GitHubRateLimit.resources(of: ["git", "ls-remote"]).isEmpty)
    }

    @Test func readsGHsRateLimitMessages() {
        #expect(GitHubRateLimit.limit(in: graphQLRefusal) == .primary)
        let rest = Shell.Failure(command: "gh api", status: 1, stderr: "gh: API rate limit exceeded for user ID 1. (HTTP 403)")
        #expect(GitHubRateLimit.limit(in: rest) == .primary)
        let secondary = Shell.Failure(
            command: "gh api", status: 1, stderr: "gh: You have exceeded a secondary rate limit. Please wait a few minutes. (HTTP 403)")
        #expect(GitHubRateLimit.limit(in: secondary) == .secondary)
        #expect(GitHubRateLimit.limit(in: Shell.Failure(command: "gh pr view", status: 1, stderr: "no pull requests found")) == nil)
    }

    @Test func resumesAtTheExhaustedBudgetsReset() {
        let headers = "HTTP/2.0 200 OK\nX-Ratelimit-Remaining: 0\r\nX-Ratelimit-Reset: 1800000900\r\n\r\n{}"
        #expect(GitHubRateLimit.resumeDate(headers: headers, now: now) == Date(timeIntervalSince1970: 1_800_000_900))
        #expect(GitHubRateLimit.resumeDate(headers: "HTTP/2.0 403\nRetry-After: 30\n", now: now) == now.addingTimeInterval(30))
        // A budget with points left says nothing about when the refusal ends.
        #expect(GitHubRateLimit.resumeDate(headers: "HTTP/2.0 200\nX-Ratelimit-Remaining: 12\nX-Ratelimit-Reset: 1800000900\n", now: now) == nil)
    }

    @Test func aRefusalPausesItsBudgetUntilReset() async throws {
        let limit = GitHubRateLimit { _ in "HTTP/2.0 200 OK\nX-Ratelimit-Remaining: 0\nX-Ratelimit-Reset: 1800000900\n\n" }
        let paused = await limit.pause(after: graphQLRefusal, resources: [.graphql], now: now)
        #expect(paused?.until == Date(timeIntervalSince1970: 1_800_000_900))
        await #expect(throws: GitHubRateLimit.Paused.self) { try await limit.admit([.graphql], now: now.addingTimeInterval(60)) }
        try await limit.admit([.core], now: now.addingTimeInterval(60))
        try await limit.admit([.graphql], now: Date(timeIntervalSince1970: 1_800_000_901))
    }

    @Test func secondaryLimitsPauseEverythingAndBackOff() async throws {
        let limit = GitHubRateLimit { _ in "" }
        let secondary = Shell.Failure(command: "gh api", status: 1, stderr: "gh: secondary rate limit (HTTP 403)")
        #expect(await limit.pause(after: secondary, resources: [.core], now: now)?.until == now.addingTimeInterval(60))
        await #expect(throws: GitHubRateLimit.Paused.self) { try await limit.admit([.graphql], now: now) }
        let later = now.addingTimeInterval(61)
        #expect(await limit.pause(after: secondary, resources: [.core], now: later)?.until == later.addingTimeInterval(120))
        await limit.succeeded()
        let afterSuccess = later.addingTimeInterval(121)
        #expect(await limit.pause(after: secondary, resources: [.core], now: afterSuccess)?.until == afterSuccess.addingTimeInterval(60))
    }

    @Test func otherFailuresPassThrough() async {
        let limit = GitHubRateLimit { _ in "" }
        let failure = Shell.Failure(command: "gh pr view", status: 1, stderr: "Could not resolve to a PullRequest")
        #expect(await limit.pause(after: failure, resources: [.graphql], now: now) == nil)
    }
}

struct ReviewThreadCountTests {
    @Test func asksForTheKnownThreadsWithRoomForNewOnes() {
        #expect(ReviewThreadCounts.page(forCount: 0) == 5)
        #expect(ReviewThreadCounts.page(forCount: 12) == 17)
        #expect(ReviewThreadCounts.page(forCount: 98) == 100)
        #expect(ReviewThreadCounts.page(forCount: nil) == 100)
    }

    @Test func readsTheConversationsThreadCount() {
        let data = Data(#"{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":7,"nodes":[]}}}}}"#.utf8)
        #expect(ConversationClient.reviewThreadCount(in: data) == 7)
        #expect(ConversationClient.reviewThreadCount(in: Data(#"{"data":{"repository":null}}"#.utf8)) == nil)
    }

    @Test func readsThreadCountsFromInboxEnrichment() {
        let item = { (id: String, number: Int) in
            InboxItem(
                id: id, reason: "mention", kind: .pullRequest, title: "T", repo: "o/r", number: number,
                url: URL(string: "https://github.com/o/r/pull/\(number)")!, updatedAt: .now, unread: true)
        }
        let data = Data(#"""
            {"data":{"n0":{"pullRequest":{"state":"OPEN","isDraft":false,"reviewThreads":{"totalCount":3},"commits":{"nodes":[]}}},
            "n1":null}}
            """#.utf8)
        let counts = NotificationsClient.parseReviewThreadCounts(data, batch: [item("a", 1), item("b", 2)])
        #expect(counts == [PullRequestRef(repo: "o/r", number: 1): 3])
    }
}
