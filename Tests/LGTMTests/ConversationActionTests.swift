import Foundation
import Testing
@testable import LGTMApp

struct ConversationActionTests {
    private let alice = GitHubActor(login: "alice", isBot: false)

    /// An open PR by alice with one comment and one review thread, everything allowed unless a test takes it away.
    private func conversation(issue: Bool = false, state: String = "OPEN") -> PRConversation {
        var conversation = PRConversation(
            url: "u", updatedAt: .now, viewer: "me", state: state, isDraft: false, isIssue: issue, mergeable: "MERGEABLE")
        conversation.id = "PR_1"
        conversation.can = ViewerAbilities(
            update: true, react: true, comment: true, close: true, reopen: true, label: true, assign: true, merge: true,
            review: !issue)
        var comment = TimelineItem(id: "IC_1", kind: .comment, at: .now, actor: alice, body: "Hi")
        comment.can = CommentAbilities(update: true, delete: true, react: true)
        comment.reactions = [ReactionGroup(content: "HEART", count: 2, viewerHasReacted: true)]
        let threadComment = ConversationComment(
            id: "RC_1", author: alice, body: "Rename", at: .now, can: CommentAbilities(update: false, delete: false, react: true))
        let thread = ConversationThread(
            id: "T_1-R_1", threadId: "T_1", can: ThreadAbilities(reply: true, resolve: true, unresolve: false), path: "a.swift",
            line: 3, isResolved: false, isOutdated: false, hunk: [], comments: [threadComment])
        let review = TimelineItem(id: "R_1", kind: .review, at: .now, actor: alice, verdict: "COMMENTED", threads: [thread])
        conversation.items = [comment, review]
        conversation.unresolvedThreads = 1
        return conversation
    }

    private func request(_ action: String, id: String? = nil, kind: String? = nil, body: String? = nil) -> ConversationRequest {
        ConversationRequest(action: action, id: id, kind: kind, body: body)
    }

    // MARK: - Arguments

    @Test func mutationsGoThroughGraphQLWithTheirIdsAndText() {
        let comment = ConversationMutation.comment(subjectId: "PR_1", body: "Looks good").arguments
        #expect(comment.prefix(4) == ["gh", "api", "graphql", "-f"])
        #expect(comment[4].contains("addComment(input: {subjectId: $subject, body: $body})"))
        #expect(Array(comment.suffix(4)) == ["-f", "subject=PR_1", "-f", "body=Looks good"])
        #expect(ConversationMutation.reply(threadId: "T_1", body: "Done").arguments.suffix(4) == ["-f", "thread=T_1", "-f", "body=Done"])
        #expect(ConversationMutation.resolve(threadId: "T_1").arguments[4].contains("resolveReviewThread"))
        #expect(ConversationMutation.unresolve(threadId: "T_1").arguments[4].contains("unresolveReviewThread"))
        #expect(ConversationMutation.closeIssue(id: "I_1", reason: .notPlanned).arguments.suffix(2) == ["-f", "reason=NOT_PLANNED"])
        #expect(ConversationMutation.review(pullRequestId: "PR_1", event: .requestChanges, body: "No").arguments
            .contains("event=REQUEST_CHANGES"))
        #expect(ConversationMutation.react(subjectId: "IC_1", content: "ROCKET").arguments[4].contains("addReaction"))
        #expect(ConversationMutation.unreact(subjectId: "IC_1", content: "ROCKET").arguments[4].contains("removeReaction"))
    }

    @Test func eachCommentKindEditsAndDeletesWithItsOwnMutation() {
        #expect(ConversationMutation.editComment(.issueComment, id: "1", body: "b").arguments[4].contains("updateIssueComment"))
        #expect(ConversationMutation.editComment(.reviewComment, id: "1", body: "b").arguments[4].contains("updatePullRequestReviewComment"))
        #expect(ConversationMutation.editComment(.review, id: "1", body: "b").arguments[4].contains("updatePullRequestReview("))
        #expect(ConversationMutation.deleteComment(.issueComment, id: "1").arguments[4].contains("deleteIssueComment"))
        #expect(ConversationMutation.deleteComment(.reviewComment, id: "1").arguments[4].contains("deletePullRequestReviewComment"))
    }

    @Test func labelsAndAssigneesGoAsIdArrays() {
        let label = PRLabel(name: "bug", color: "d73a4a", id: "LA_1")
        #expect(ConversationMutation.addLabel(subjectId: "PR_1", label: label).arguments.suffix(2) == ["-f", "labels[]=LA_1"])
        let user = GitHubActor(login: "bob", isBot: false, id: "U_1")
        let remove = ConversationMutation.removeAssignee(subjectId: "PR_1", user: user).arguments
        #expect(remove[4].contains("removeAssigneesFromAssignable") && remove.suffix(2) == ["-f", "users[]=U_1"])
        #expect(GraphQL.arguments("q", ["ids": ["a", "b"], "n": 3]).suffix(6) == ["-f", "ids[]=a", "-f", "ids[]=b", "-F", "n=3"])
    }

    @Test func titleEditsUseThePullRequestsOrIssuesUpdate() {
        #expect(ConversationMutation.editPullRequest(id: "PR_1", title: "T", body: "B").arguments[4].contains("updatePullRequest"))
        #expect(ConversationMutation.editIssue(id: "I_1", title: "T", body: "B").arguments[4].contains("updateIssue("))
    }

    @Test func unsubscribingMutesTheNotificationThread() {
        #expect(NotificationsClient.unsubscribeCommand("42") == ["gh", "api", "--method", "DELETE", "notifications/threads/42/subscription"])
        #expect(NotificationsClient.subscribeCommand("42") == [
            "gh", "api", "--method", "PUT", "notifications/threads/42/subscription", "-F", "ignored=false",
        ])
        #expect(NotificationsClient.unsubscribeCommand("../x").contains("notifications/threads/invalid/subscription"))
    }

    // MARK: - What the viewer may do

    @Test func commentingNeedsTextAndPermission() {
        var pr = conversation()
        #expect(request("comment", body: "  Hi  ").mutations(for: pr) == [.comment(subjectId: "PR_1", body: "Hi")])
        #expect(request("comment", body: "  ").mutations(for: pr) == nil)
        pr.can.comment = false
        #expect(request("comment", body: "Hi").mutations(for: pr) == nil)
    }

    @Test func closeWithCommentPostsTheCommentFirstAndIssuesTakeAReason() {
        let pr = conversation()
        #expect(request("close", body: "Bye").mutations(for: pr) == [.comment(subjectId: "PR_1", body: "Bye"), .closePullRequest(id: "PR_1")])
        var close = request("close")
        close.reason = "NOT_PLANNED"
        #expect(close.mutations(for: conversation(issue: true)) == [.closeIssue(id: "PR_1", reason: .notPlanned)])
        #expect(request("close").mutations(for: conversation(issue: true)) == [.closeIssue(id: "PR_1", reason: .completed)])
        var denied = conversation()
        denied.can.close = false
        #expect(request("close").mutations(for: denied) == nil)
        #expect(request("close").mutations(for: conversation(state: "CLOSED")) == nil)
        #expect(request("reopen").mutations(for: conversation(issue: true, state: "CLOSED")) == [.reopenIssue(id: "PR_1")])
        #expect(request("reopen").mutations(for: pr) == nil)
    }

    @Test func threadActionsFollowTheThreadsAbilities() {
        var pr = conversation()
        #expect(request("reply", id: "T_1", body: "Ok").mutations(for: pr) == [.reply(threadId: "T_1", body: "Ok")])
        #expect(request("resolve", id: "T_1").mutations(for: pr) == [.resolve(threadId: "T_1")])
        #expect(request("unresolve", id: "T_1").mutations(for: pr) == nil)
        #expect(request("reply", id: "T_9", body: "Ok").mutations(for: pr) == nil)
        pr.items[1].threads[0].can = ThreadAbilities()
        #expect(request("reply", id: "T_1", body: "Ok").mutations(for: pr) == nil)
        #expect(request("resolve", id: "T_1").mutations(for: pr) == nil)
    }

    @Test func onlyCommentsTheViewerMayChangeCanBeEditedOrDeleted() {
        let pr = conversation()
        #expect(request("edit", id: "IC_1", kind: "IssueComment", body: "New").mutations(for: pr) == [
            .editComment(.issueComment, id: "IC_1", body: "New"),
        ])
        #expect(request("delete", id: "IC_1", kind: "IssueComment").mutations(for: pr) == [.deleteComment(.issueComment, id: "IC_1")])
        #expect(request("edit", id: "RC_1", kind: "PullRequestReviewComment", body: "New").mutations(for: pr) == nil)
        #expect(request("delete", id: "RC_1", kind: "PullRequestReviewComment").mutations(for: pr) == nil)
        #expect(request("delete", id: "R_1", kind: "PullRequestReview").mutations(for: pr) == nil)
        #expect(request("edit", id: "IC_1", kind: "Bogus", body: "New").mutations(for: pr) == nil)
    }

    @Test func reactingTogglesTheViewersOwnReaction() {
        var pr = conversation()
        var react = request("react", id: "IC_1")
        react.content = "HEART"
        #expect(react.mutations(for: pr) == [.unreact(subjectId: "IC_1", content: "HEART")])
        react.content = "EYES"
        #expect(react.mutations(for: pr) == [.react(subjectId: "IC_1", content: "EYES")])
        react.content = "<script>"
        #expect(react.mutations(for: pr) == nil)
        react = request("react", id: "PR_1")
        react.content = "THUMBS_UP"
        #expect(react.mutations(for: pr) == [.react(subjectId: "PR_1", content: "THUMBS_UP")])
        pr.can.react = false
        #expect(react.mutations(for: pr) == nil)
    }

    @Test func draftStateAndReviewsDependOnThePullRequest() {
        var pr = conversation()
        #expect(request("draft").mutations(for: pr) == [.convertToDraft(pullRequestId: "PR_1")])
        #expect(request("ready").mutations(for: pr) == nil)
        pr.isDraft = true
        #expect(request("ready").mutations(for: pr) == [.markReady(pullRequestId: "PR_1")])
        #expect(request("ready").mutations(for: conversation(issue: true)) == nil)
        var approve = request("review")
        approve.event = "APPROVE"
        #expect(approve.mutations(for: conversation()) == [.review(pullRequestId: "PR_1", event: .approve, body: "")])
        var changes = request("review")
        changes.event = "REQUEST_CHANGES"
        #expect(changes.mutations(for: conversation()) == nil)
        changes.body = "Fix it"
        #expect(changes.mutations(for: conversation()) == [.review(pullRequestId: "PR_1", event: .requestChanges, body: "Fix it")])
        var own = conversation()
        own.can.review = false
        #expect(approve.mutations(for: own) == nil)
    }

    // MARK: - Optimistic copies

    @Test func aFetchStartedBeforeAResolveLandedKeepsItResolved() {
        let subject = ConversationSubject.pullRequest(PullRequestRef(repo: "o/r", number: 1))
        let stale = conversation()
        var changes = UnconfirmedChanges()
        let change = changes.begin([.resolve(threadId: "T_1")], on: subject)
        changes.landed(change, fetchesStarted: 1)
        // Fetch 1 started before the resolve landed, so it still shows the thread open.
        let first = changes.settle(stale, fetch: 1, of: subject)
        #expect(first.items[1].threads[0].isResolved && first.unresolvedThreads == 0)
        // Fetch 2 started after, so GitHub's copy is the truth again.
        #expect(!changes.settle(stale, fetch: 2, of: subject).items[1].threads[0].isResolved)
    }

    @Test func reapplyingAResolveGitHubAlreadyHasCountsItOnce() {
        let resolved = conversation().applying(.resolve(threadId: "T_1"))
        #expect(resolved.applying(.resolve(threadId: "T_1")).unresolvedThreads == 0)
        #expect(resolved.items[1].threads[0].resolvedBy == resolved.viewer)
        #expect(resolved.applying(.unresolve(threadId: "T_1")).items[1].threads[0].resolvedBy == nil)
        #expect(conversation().applying(.unresolve(threadId: "T_1")).unresolvedThreads == 1)
    }

    @Test func theOptimisticCopyShowsTheChangeAtOnce() {
        let pr = conversation()
        let resolved = pr.applying(.resolve(threadId: "T_1"))
        #expect(resolved.items[1].threads[0].isResolved && resolved.items[1].threads[0].can.unresolve)
        #expect(resolved.unresolvedThreads == 0)
        let unreacted = pr.applying(.unreact(subjectId: "IC_1", content: "HEART"))
        #expect(unreacted.items[0].reactions == [ReactionGroup(content: "HEART", count: 1, viewerHasReacted: false)])
        let reacted = pr.applying(.react(subjectId: "PR_1", content: "ROCKET"))
        #expect(reacted.reactions == [ReactionGroup(content: "ROCKET", count: 1, viewerHasReacted: true)])
        let commented = pr.applying(.comment(subjectId: "PR_1", body: "New"))
        #expect(commented.items.first?.pending == true && commented.items.first?.actor?.login == "me")
        let replied = pr.applying(.reply(threadId: "T_1", body: "Ok"))
        #expect(replied.items[1].threads[0].comments.map(\.body) == ["Rename", "Ok"])
        #expect(pr.applying(.deleteComment(.issueComment, id: "IC_1")).items.map(\.id) == ["R_1"])
        #expect(pr.applying(.editComment(.reviewComment, id: "RC_1", body: "Renamed")).items[1].threads[0].comments[0].body == "Renamed")
        let closed = conversation(issue: true).applying(.closeIssue(id: "PR_1", reason: .notPlanned))
        #expect(closed.state == "CLOSED" && closed.stateReason == "NOT_PLANNED")
        #expect(pr.applying(.convertToDraft(pullRequestId: "PR_1")).isDraft)
    }

    @Test func aSubmittedReviewUpdatesTheViewersVerdictAtOnce() {
        var pr = conversation()
        pr.reviewers = [ReviewerVerdict(reviewer: alice, verdict: "APPROVED"),
                        ReviewerVerdict(reviewer: GitHubActor(login: "me", isBot: false), verdict: "REQUESTED")]
        let approved = pr.applying(.review(pullRequestId: "PR_1", event: .approve, body: ""))
        #expect(approved.reviewers.map(\.verdict) == ["APPROVED", "APPROVED"])
        let commented = approved.applying(.review(pullRequestId: "PR_1", event: .comment, body: "Nit"))
        #expect(commented.reviewers.map(\.verdict) == ["APPROVED", "APPROVED"])
        let unrequested = conversation().applying(.submitReview(pullRequestId: "PR_1", event: .requestChanges, body: "No", threads: []))
        #expect(unrequested.reviewers.map(\.reviewer.login) == ["me"] && unrequested.reviewers[0].verdict == "CHANGES_REQUESTED")
    }

    // MARK: - Parsing what GitHub allows

    @Test func parsesTheViewersAbilitiesReactionsAndAssignees() throws {
        let fixture = """
            {"data": {"viewer": {"login": "me", "avatarUrl": "https://me"}, "repository": {"viewerPermission": "WRITE",
              "pullRequest": {
              "id": "PR_1", "locked": false, "viewerCanUpdate": true, "viewerCanReact": true, "viewerCanClose": true,
              "viewerCanReopen": false, "viewerCanLabel": true, "viewerCanAssign": false, "viewerDidAuthor": false,
              "reactionGroups": [{"content": "THUMBS_UP", "viewerHasReacted": true, "reactors": {"totalCount": 3}},
                                 {"content": "EYES", "viewerHasReacted": false, "reactors": {"totalCount": 0}}],
              "assignees": {"nodes": [{"id": "U_1", "login": "bob", "avatarUrl": null}]},
              "labels": {"nodes": [{"id": "LA_1", "name": "bug", "color": "d73a4a", "description": "Broken"}]},
              "url": "https://github.com/o/r/pull/7", "updatedAt": "2026-12-05T10:00:00Z", "state": "OPEN", "isDraft": false,
              "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": null,
              "reviewRequests": {"nodes": []}, "latestReviews": {"nodes": []}, "commits": {"nodes": []},
              "reviewThreads": {"nodes": [
                {"id": "T_1", "isResolved": false, "isOutdated": false, "path": "a.swift", "line": 1, "originalLine": 1,
                 "viewerCanReply": true, "viewerCanResolve": false, "viewerCanUnresolve": false,
                 "comments": {"nodes": [{"id": "RC_1", "author": {"login": "me", "__typename": "User"}, "body": "x",
                   "createdAt": "2026-12-02T10:00:00Z", "url": null, "diffHunk": null, "pullRequestReview": null,
                   "viewerCanUpdate": true, "viewerCanDelete": true, "viewerCanReact": false, "reactionGroups": []}]}}]},
              "timelineItems": {"nodes": [
                {"__typename": "IssueComment", "id": "IC_1", "author": {"login": "alice", "__typename": "User"}, "body": "Hi",
                 "createdAt": "2026-12-01T10:00:00Z", "url": "i1", "viewerCanUpdate": false, "viewerCanDelete": false,
                 "viewerCanReact": true, "reactionGroups": [{"content": "HEART", "viewerHasReacted": false, "reactors": {"totalCount": 1}}]}]}
            }}}}
            """
        let pr = try ConversationClient.parse(Data(fixture.utf8))
        #expect(pr.id == "PR_1" && pr.viewerAvatarURL == "https://me" && !pr.viewerDidAuthor)
        #expect(pr.can == ViewerAbilities(
            update: true, react: true, comment: true, close: true, reopen: false, label: true, assign: false, merge: true, review: true,
            requestReviewers: true))
        #expect(pr.reactions == [ReactionGroup(content: "THUMBS_UP", count: 3, viewerHasReacted: true)])
        #expect(pr.assignees.map(\.id) == ["U_1"] && pr.labels == [PRLabel(name: "bug", color: "d73a4a", id: "LA_1", description: "Broken")])
        let comment = try #require(pr.items.first { $0.id == "IC_1" })
        #expect(comment.can == CommentAbilities(update: false, delete: false, react: true))
        #expect(comment.reactions == [ReactionGroup(content: "HEART", count: 1, viewerHasReacted: false)])
        let thread = try #require(pr.items.flatMap(\.threads).first)
        #expect(thread.threadId == "T_1" && thread.can == ThreadAbilities(reply: true, resolve: false, unresolve: false))
        #expect(thread.comments[0].can == CommentAbilities(update: true, delete: true, react: false))

        // Nobody was asked to review it, which only matters to someone who can ask.
        #expect(pr.needsReviewer)
        let readOnly = try ConversationClient.parse(Data(fixture.replacing("\"WRITE\"", with: "\"READ\"").utf8))
        #expect(!readOnly.needsReviewer && !readOnly.hasNoReviewers)
    }

    @Test func aLockedConversationOnlyTakesCommentsFromWriters() {
        #expect(ViewerAbilities.canWrite("MAINTAIN") && !ViewerAbilities.canWrite("TRIAGE") && !ViewerAbilities.canWrite(nil))
    }

    @Test func askingForReviewersTakesTriageAccess() {
        #expect(ViewerAbilities.canRequestReviewers("TRIAGE") && ViewerAbilities.canRequestReviewers("WRITE"))
        #expect(!ViewerAbilities.canRequestReviewers("READ") && !ViewerAbilities.canRequestReviewers(nil))
    }

    // MARK: - Review destination

    @Test func reviewsGoToClaudeUnlessItIsSomeoneElsesPullRequest() {
        #expect(ReviewDestination.defaultFor(isPullRequest: false, viewerDidAuthor: false, hasSession: false) == .claude)
        #expect(ReviewDestination.defaultFor(isPullRequest: true, viewerDidAuthor: true, hasSession: false) == .claude)
        #expect(ReviewDestination.defaultFor(isPullRequest: true, viewerDidAuthor: false, hasSession: true) == .claude)
        #expect(ReviewDestination.defaultFor(isPullRequest: true, viewerDidAuthor: nil, hasSession: false) == .claude)
        #expect(ReviewDestination.defaultFor(isPullRequest: true, viewerDidAuthor: false, hasSession: false) == .github)
    }

    @Test func claudeFixesTheUsersOwnWorkAndOnlyAnswersOnOthers() {
        #expect(ClaudeAccess.defaultFor(viewerDidAuthor: true) == .edit)
        #expect(ClaudeAccess.defaultFor(viewerDidAuthor: nil) == .edit)
        #expect(ClaudeAccess.defaultFor(viewerDidAuthor: false) == .readOnly)
    }

    private func pending(new: ClosedRange<Int>? = nil, old: ClosedRange<Int>? = nil, text: String = "Fix") -> ReviewComment {
        ReviewComment(
            id: "c", path: "a.swift", startKey: "n1", endKey: "n2", newStart: new?.lowerBound, newEnd: new?.upperBound,
            oldStart: old?.lowerBound, oldEnd: old?.upperBound, lines: [], text: text)
    }

    @Test func pendingCommentsBecomeThreadsOnTheirSideAndRange() throws {
        let single = try #require(DraftReviewThread(pending(new: 12...12)))
        #expect(single.line == 12 && single.side == "RIGHT" && single.startLine == nil && single.startSide == nil)
        let range = try #require(DraftReviewThread(pending(new: 3...7)))
        #expect(range.startLine == 3 && range.line == 7 && range.startSide == "RIGHT")
        let removed = try #require(DraftReviewThread(pending(old: 9...10)))
        #expect(removed.side == "LEFT" && removed.startLine == 9 && removed.line == 10)
        #expect(DraftReviewThread(pending()) == nil)
        #expect(DraftReviewThread(pending(new: 1...1, text: "  ")) == nil)
    }

    @Test func aReviewWithLineCommentsGoesAsJSONOnStdin() throws {
        let thread = try #require(DraftReviewThread(pending(new: 3...4, text: "Rename")))
        let mutation = ConversationMutation.submitReview(pullRequestId: "PR_1", event: .comment, body: "Thanks", threads: [thread])
        #expect(mutation.arguments == ["gh", "api", "graphql", "--input", "-"])
        let input = try #require(mutation.input)
        let request = try #require(try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        #expect((request["query"] as? String)?.contains("threads: $threads") == true)
        let variables = try #require(request["variables"] as? [String: Any])
        #expect(variables["pr"] as? String == "PR_1" && variables["event"] as? String == "COMMENT" && variables["body"] as? String == "Thanks")
        let threads = try #require(variables["threads"] as? [[String: Any]])
        #expect(threads.count == 1 && threads[0]["path"] as? String == "a.swift" && threads[0]["line"] as? Int == 4)
        #expect(threads[0]["startLine"] as? Int == 3 && threads[0]["side"] as? String == "RIGHT" && threads[0]["body"] as? String == "Rename")
        #expect(ConversationMutation.review(pullRequestId: "PR_1", event: .approve, body: "").input == nil)
    }
}
