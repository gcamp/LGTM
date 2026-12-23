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
             "startedAt": "2026-12-02T10:00:00Z", "completedAt": "2026-12-02T10:01:30Z", "isRequired": true,
             "checkSuite": {"app": {"logoUrl": "logo"}, "workflowRun": {"event": "pull_request", "workflow": {"name": "Tests"}}}},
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

    @Test func readsTheReviewThreadCount() throws {
        let counted = Self.fixture.replacingOccurrences(of: #""reviewThreads": {"nodes""#, with: #""reviewThreads": {"totalCount": 7, "nodes""#)
        #expect(try ConversationClient.parseCountingThreads(Data(counted.utf8)).threadCount == 7)
        #expect(try ConversationClient.parseCountingThreads(Data(Self.fixture.utf8)).threadCount == nil)
    }

    @Test func readsMentionableUsers() throws {
        let data = Data("""
            {"data": {"repository": {"mentionableUsers": {"nodes": [
              {"login": "felix", "name": "Félix", "avatarUrl": "https://a/1"}, {"login": "fern", "name": null}]}}}}
            """.utf8)
        let users = try ConversationClient.parseMentionable(data)
        #expect(users == [MentionCandidate(login: "felix", name: "Félix", avatarURL: "https://a/1"), MentionCandidate(login: "fern")])
    }

    @Test func readsReferableIssuesAndPullRequests() throws {
        let data = Data("""
            {"data": {"search": {"nodes": [
              {"__typename": "Issue", "number": 7, "title": "Crash", "state": "OPEN", "stateReason": null},
              {"__typename": "Issue", "number": 6, "title": "Dup", "state": "CLOSED", "stateReason": "NOT_PLANNED"},
              {"__typename": "Issue", "number": 5, "title": "Done", "state": "CLOSED", "stateReason": "COMPLETED"},
              {"__typename": "PullRequest", "number": 4, "title": "WIP", "state": "OPEN", "isDraft": true},
              {"__typename": "PullRequest", "number": 3, "title": "Landed", "state": "MERGED", "isDraft": false},
              {"__typename": "PullRequest", "number": 2, "title": "Dropped", "state": "CLOSED", "isDraft": false}]}}}
            """.utf8)
        let found = try ConversationClient.parseIssueSearch(data)
        #expect(found.map(\.state) == ["open", "not-planned", "completed", "draft", "merged", "closed"])
        #expect(found.map(\.isIssue) == [true, true, true, false, false, false])
        #expect(found.first == IssueCandidate(number: 7, title: "Crash", state: "open", isIssue: true))

        let byNumber = Data("""
            {"data": {"repository": {"issueOrPullRequest": {"__typename": "PullRequest", "number": 12, "title": "Fix", "state": "OPEN", "isDraft": false}}}}
            """.utf8)
        #expect(try ConversationClient.parseIssueByNumber(byNumber) == [IssueCandidate(number: 12, title: "Fix", state: "open", isIssue: false)])
    }

    @Test func readsEmojiShortcodes() throws {
        let data = Data("""
            {"smile": "https://github.githubassets.com/images/icons/emoji/unicode/1f604.png?v8",
             "family_man_woman_boy": "https://github.githubassets.com/images/icons/emoji/unicode/1f468-1f469-1f466.png?v8",
             "basketball_man": "https://github.githubassets.com/images/icons/emoji/unicode/26f9-2642.png?v8",
             "hash": "https://github.githubassets.com/images/icons/emoji/unicode/0023-20e3.png?v8",
             "heart": "https://github.githubassets.com/images/icons/emoji/unicode/2764.png?v8",
             "scotland": "https://github.githubassets.com/images/icons/emoji/unicode/1f3f4-e0067-e0062-e0073-e0063-e0074-e007f.png?v8",
             "us": "https://github.githubassets.com/images/icons/emoji/unicode/1f1fa-1f1f8.png?v8",
             "octocat": "https://github.githubassets.com/images/icons/emoji/octocat.png?v8"}
            """.utf8)
        let emojis = try ConversationClient.parseEmojis(data)
        #expect(emojis.map(\.name) == ["basketball_man", "family_man_woman_boy", "hash", "heart", "octocat", "scotland", "smile", "us"])
        let glyphs = ["\u{26F9}\u{FE0F}\u{200D}\u{2642}\u{FE0F}", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F466}", "#\u{FE0F}\u{20E3}",
                      "\u{2764}\u{FE0F}", nil, "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}", "\u{1F604}", "\u{1F1FA}\u{1F1F8}"]
        #expect(emojis.map { $0.glyph?.unicodeScalars.map(\.value) } == glyphs.map { $0?.unicodeScalars.map(\.value) })
        #expect(emojis.map(\.glyph?.count) == [1, 1, 1, 1, nil, 1, 1, 1])
        #expect(emojis[4].imageURL == "https://github.githubassets.com/images/icons/emoji/octocat.png?v8")
    }

    @Test func ranksEmojiPrefixMatchesFirst() {
        let emojis = ["grinning_smiley", "smile", "smiley", "smiling_imp", "nosmile", "heart"].map { EmojiCandidate(name: $0) }
        #expect(ConversationClient.matchingEmoji("smi", in: emojis).map(\.name)
            == ["smile", "smiley", "smiling_imp", "grinning_smiley", "nosmile"])
        #expect(ConversationClient.matchingEmoji("smi", in: emojis, limit: 2).map(\.name) == ["smile", "smiley"])
    }

    @Test func ordersTheTimelineNewestFirst() throws {
        let items = try parse().items
        #expect(items.map(\.id) == ["L1", "P3", "I1", "R1", "E1", "P1"])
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

    @Test func attachesThreadsAndKeepsRepliesInTheirThread() throws {
        let items = try parse().items
        let review = try #require(items.first { $0.id == "R1" })
        #expect(review.verdict == "CHANGES_REQUESTED")
        #expect(review.threads.first?.comments.map(\.id) == ["C1", "C2"])
        #expect(review.threads.first?.hunk == [" a", "-b", "+c"])
        // The reply shows only in the original review's thread, as on GitHub.
        #expect(!items.contains { $0.kind == .threadComments })
        // The bot's empty "commented" review carries nothing to show.
        #expect(!items.contains { $0.id == "R2" })
    }

    /// GitHub calls an approval from someone without write access recommended, and still requires another.
    @Test func approvalWithoutWriteAccessIsOnlyRecommended() throws {
        let approved = Self.fixture.replacingOccurrences(
            of: #""state": "CHANGES_REQUESTED""#, with: #""state": "APPROVED", "authorCanPushToRepository": false"#)
        let conversation = try ConversationClient.parse(Data(approved.utf8))
        #expect(conversation.reviewers.map(\.verdict) == ["REQUESTED", "APPROVAL_RECOMMENDED", "COMMENTED"])
        #expect(conversation.items.first { $0.id == "R1" }?.verdict == "APPROVAL_RECOMMENDED")
        #expect(GitHubClient.verdict("APPROVED", authorCanPush: true) == "APPROVED")
        #expect(GitHubClient.verdict("CHANGES_REQUESTED", authorCanPush: false) == "CHANGES_REQUESTED")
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
        let failed = try #require(conversation.checks.first)
        #expect(failed.name == "Tests / test" && failed.event == "pull_request" && failed.required && failed.logo == "logo")
        #expect(failed.completedAt?.timeIntervalSince(try #require(failed.startedAt)) == 90)
        #expect(conversation.checksFailing && conversation.hasChangesRequested)
        #expect(conversation.unresolvedThreads == 1)
        #expect(conversation.reviewers.map(\.verdict) == ["REQUESTED", "CHANGES_REQUESTED", "COMMENTED"])
        #expect(conversation.viewer == "me")
    }

    @Test func opensTrialsOnChangesAndPullRequestsOnTheConversation() {
        let trial = ReviewTarget.trial("t")
        let pr = ReviewTarget.pullRequest(PullRequestRef(repo: "o/r", number: 7))
        #expect(ReviewPane.defaultPane(for: trial) == .changes)
        #expect(ReviewPane.defaultPane(for: pr) == .conversation)
        #expect(ReviewPane.resolve(for: pr, hasConversation: true, chosen: nil) == .conversation)
        #expect(ReviewPane.resolve(for: pr, hasConversation: true, chosen: .changes) == .changes)
        #expect(ReviewPane.resolve(for: trial, hasConversation: true, chosen: .conversation) == .conversation)
        #expect(ReviewPane.resolve(for: pr, hasConversation: false, chosen: .conversation) == .changes)
    }
}
