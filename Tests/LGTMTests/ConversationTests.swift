import Foundation
import Testing
@testable import LGTMApp

struct ConversationTests {
    private static let fixture = """
        {"data": {"viewer": {"login": "me"}, "repository": {"pullRequest": {
          "url": "https://github.com/o/r/pull/7", "updatedAt": "2026-12-05T10:00:00Z", "state": "OPEN", "isDraft": false,
          "mergeable": "MERGEABLE", "mergeStateStatus": "BLOCKED", "reviewDecision": "CHANGES_REQUESTED",
          "labels": {"nodes": [{"name": "bug", "color": "d73a4a"}]},
          "reviewRequests": {"nodes": [{"requestedReviewer": {"__typename": "Team", "name": "infra"}}]},
          "latestReviews": {"nodes": [
            {"author": {"login": "alice", "__typename": "User"}, "state": "CHANGES_REQUESTED"},
            {"author": {"login": "github-actions", "__typename": "Bot"}, "state": "COMMENTED"}]},
          "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE", "contexts": {"nodes": [
            {"__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "SUCCESS", "detailsUrl": null,
             "checkSuite": {"workflowRun": {"workflow": {"name": "CI"}}}},
            {"__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "FAILURE", "detailsUrl": null,
             "checkSuite": null},
            {"__typename": "StatusContext", "context": "deploy", "state": "PENDING", "targetUrl": null}]}}}}]},
          "reviewThreads": {"nodes": [
            {"id": "T1", "isResolved": false, "isOutdated": false, "path": "a.swift", "line": 12, "originalLine": 12,
             "comments": {"nodes": [
               {"id": "C1", "author": {"login": "alice", "__typename": "User"}, "body": "Rename this.",
                "createdAt": "2026-12-02T10:00:00Z", "url": "u1", "diffHunk": "@@ -1,2 +1,3 @@\\n a\\n-b\\n+c",
                "pullRequestReview": {"id": "R1"}},
               {"id": "C2", "author": {"login": "me", "__typename": "User"}, "body": "Done.",
                "createdAt": "2026-12-04T10:00:00Z", "url": "u2", "diffHunk": null, "pullRequestReview": {"id": "R9"}}]}}]},
          "timelineItems": {"nodes": [
            {"__typename": "PullRequestCommit", "id": "P1", "url": "c1",
             "commit": {"abbreviatedOid": "aaa1111", "messageHeadline": "First", "committedDate": "2026-12-01T09:00:00Z",
                        "author": {"user": {"login": "me", "__typename": "User"}, "name": "Me"}}},
            {"__typename": "PullRequestCommit", "id": "P2", "url": "c2",
             "commit": {"abbreviatedOid": "bbb2222", "messageHeadline": "Second", "committedDate": "2026-12-01T09:05:00Z",
                        "author": {"user": {"login": "me", "__typename": "User"}, "name": "Me"}}},
            {"__typename": "ReviewRequestedEvent", "id": "E1", "createdAt": "2026-12-01T09:10:00Z",
             "actor": {"login": "me", "__typename": "User"}, "requestedReviewer": {"__typename": "User", "login": "alice"}},
            {"__typename": "PullRequestReview", "id": "R1", "author": {"login": "alice", "__typename": "User"},
             "body": "Needs work", "state": "CHANGES_REQUESTED", "submittedAt": "2026-12-02T10:00:00Z",
             "createdAt": "2026-12-02T09:00:00Z", "url": "r1"},
            {"__typename": "PullRequestReview", "id": "R2", "author": {"login": "github-actions", "__typename": "Bot"},
             "body": "", "state": "COMMENTED", "submittedAt": "2026-12-02T11:00:00Z", "createdAt": "2026-12-02T11:00:00Z",
             "url": "r2"},
            {"__typename": "IssueComment", "id": "I1", "author": {"login": "renovate[bot]", "__typename": "User"},
             "body": "Bump", "createdAt": "2026-12-03T10:00:00Z", "url": "i1"},
            {"__typename": "PullRequestCommit", "id": "P3", "url": "c3",
             "commit": {"abbreviatedOid": "ccc3333", "messageHeadline": "Third", "committedDate": "2026-12-03T12:00:00Z",
                        "author": {"user": null, "name": "Someone"}}},
            {"__typename": "LabeledEvent", "id": "L1", "createdAt": "2026-12-03T13:00:00Z",
             "actor": {"login": "me", "__typename": "User"}, "label": {"name": "bug", "color": "d73a4a"}}]}
        }}}}
        """

    private func parse() throws -> PRConversation {
        try ConversationClient.parse(Data(Self.fixture.utf8))
    }

    @Test func readsMentionableUsers() throws {
        let data = Data("""
            {"data": {"repository": {"mentionableUsers": {"nodes": [
              {"login": "felix", "name": "Félix", "avatarUrl": "https://a/1"}, {"login": "fern", "name": null}]}}}}
            """.utf8)
        let users = try ConversationClient.parseMentionable(data)
        #expect(users == [MentionCandidate(login: "felix", name: "Félix", avatarURL: "https://a/1"), MentionCandidate(login: "fern")])
    }

    @Test func ordersTheTimelineNewestFirst() throws {
        let items = try parse().items
        #expect(items.map(\.id) == ["threads-R9", "L1", "P3", "I1", "R1", "E1", "P1"])
        #expect(zip(items, items.dropFirst()).allSatisfy { $0.at >= $1.at })
    }

    @Test func dropsTheClosingThatComesWithAMerge() throws {
        let events = """
            {"__typename": "ClosedEvent", "id": "X0", "createdAt": "2026-12-04T09:00:00Z", "actor": {"login": "me", "__typename": "User"}},
            {"__typename": "ReopenedEvent", "id": "O1", "createdAt": "2026-12-04T09:30:00Z", "actor": {"login": "me", "__typename": "User"}},
            {"__typename": "MergedEvent", "id": "M1", "createdAt": "2026-12-04T10:00:00Z", "actor": {"login": "me", "__typename": "User"},
             "commit": {"abbreviatedOid": "ddd4444"}},
            {"__typename": "ClosedEvent", "id": "X1", "createdAt": "2026-12-04T10:00:00Z", "actor": {"login": "me", "__typename": "User"}},
            {"__typename": "LabeledEvent", "id": "L1",
            """
        let fixture = Self.fixture.replacingOccurrences(of: #"{"__typename": "LabeledEvent", "id": "L1","#, with: events)
        let ids = try ConversationClient.parse(Data(fixture.utf8)).items.map(\.id)
        #expect(ids.contains("M1") && !ids.contains("X1"))
        #expect(ids.contains("X0"), "a closing before the merge is real")
    }

    @Test func groupsConsecutiveCommitsOnly() throws {
        let items = try parse().items
        let commitGroups = items.filter { $0.kind == .commits }
        #expect(commitGroups.map { $0.commits.map(\.oid) } == [["ccc3333"], ["bbb2222", "aaa1111"]])
        #expect(commitGroups[1].actor?.login == "me")
        #expect(commitGroups[1].at == commitGroups[1].commits[0].at)
    }

    @Test func attachesThreadsAndSurfacesRepliesOnTheirOwn() throws {
        let items = try parse().items
        let review = try #require(items.first { $0.id == "R1" })
        #expect(review.verdict == "CHANGES_REQUESTED")
        #expect(review.threads.first?.comments.map(\.id) == ["C1", "C2"])
        #expect(review.threads.first?.hunk == [" a", "-b", "+c"])
        let reply = try #require(items.first { $0.kind == .threadComments })
        #expect(reply.threads.first?.comments.map(\.id) == ["C2"])
        #expect(reply.threads.first?.replyTo?.id == "C1")
        // The bot's empty "commented" review carries nothing to show.
        #expect(!items.contains { $0.id == "R2" })
    }

    @Test func detectsBots() throws {
        let conversation = try parse()
        let comment = try #require(conversation.items.first { $0.id == "I1" })
        #expect(comment.actor?.isBot == true)
        #expect(conversation.reviewers.first { $0.reviewer.login == "github-actions" }?.reviewer.isBot == true)
        #expect(conversation.reviewers.first { $0.reviewer.login == "alice" }?.reviewer.isBot == false)
        #expect(GitHubActor.isBot(login: "dependabot[bot]", typename: nil))
        #expect(!GitHubActor.isBot(login: "alice", typename: "User"))
    }

    @Test func summarizesChecksReviewersAndState() throws {
        let conversation = try parse()
        #expect(conversation.checks.map(\.state) == [.failed, .pending, .passed])
        #expect(conversation.checks.last?.name == "CI / build")
        #expect(conversation.checksFailing && conversation.hasChangesRequested)
        #expect(conversation.unresolvedThreads == 1)
        #expect(conversation.reviewers.map(\.verdict) == ["REQUESTED", "CHANGES_REQUESTED", "COMMENTED"])
        #expect(conversation.viewer == "me")
    }

    @Test func opensTrialsOnChangesAndPullRequestsOnTheConversation() {
        let trial = ReviewTarget.trial("t")
        let pr = ReviewTarget.pullRequest(repo: "o/r", number: 7)
        #expect(ReviewPane.defaultPane(for: trial) == .changes)
        #expect(ReviewPane.defaultPane(for: pr) == .conversation)
        #expect(ReviewPane.resolve(for: pr, hasConversation: true, chosen: nil) == .conversation)
        #expect(ReviewPane.resolve(for: pr, hasConversation: true, chosen: .changes) == .changes)
        #expect(ReviewPane.resolve(for: trial, hasConversation: true, chosen: .conversation) == .conversation)
        #expect(ReviewPane.resolve(for: pr, hasConversation: false, chosen: .conversation) == .changes)
    }
}
