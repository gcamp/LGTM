import Foundation
import Testing
@testable import LGTMApp

struct MergeTests {
    // MARK: - Method and message from repo settings

    @Test func defaultMethodFollowsTheViewerWhenTheRepoStillAllowsIt() {
        var settings = RepoMergeSettings(allowed: [.merge, .squash, .rebase], viewerDefault: .squash)
        #expect(settings.defaultMethod == .squash)
        settings.allowed = [.merge, .rebase]
        #expect(settings.defaultMethod == .merge)
        settings.viewerDefault = nil
        settings.allowed = [.rebase]
        #expect(settings.defaultMethod == .rebase)
        settings.allowed = []
        #expect(settings.defaultMethod == nil)
    }

    @Test func squashMessageMatchesGitHubsPrefill() {
        var settings = RepoMergeSettings(allowed: [.squash], squashTitle: "PR_TITLE", squashMessage: "PR_BODY")
        #expect(settings.squashSubject(title: "Cap the backoff", number: 16308, onlyCommit: "wip") == "Cap the backoff (#16308)")
        #expect(settings.squashBody(prBody: "Body") == "Body")
        settings.squashTitle = "COMMIT_OR_PR_TITLE"
        #expect(settings.squashSubject(title: "Cap the backoff", number: 7, onlyCommit: "Cap it") == "Cap it (#7)")
        #expect(settings.squashSubject(title: "Cap the backoff", number: 7, onlyCommit: nil) == "Cap the backoff (#7)")
        settings.squashMessage = "BLANK"
        #expect(settings.squashBody(prBody: "Body") == "")
        settings.squashMessage = "COMMIT_MESSAGES"
        #expect(settings.squashBody(prBody: "Body") == nil)
    }

    @Test func parsesRepoSettingsAndRequiredChecks() throws {
        let json = """
            {"data":{"repository":{"mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":true,
            "autoMergeAllowed":true,"deleteBranchOnMerge":true,"viewerDefaultMergeMethod":"MERGE",
            "squashMergeCommitTitle":"COMMIT_OR_PR_TITLE","squashMergeCommitMessage":"COMMIT_MESSAGES",
            "pullRequest":{"title":"Cap it","body":"Why","url":"https://github.com/o/r/pull/9","state":"OPEN","isDraft":false,
            "mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","reviewDecision":"APPROVED","headRefName":"gcamp/cap",
            "headRefOid":"abc","baseRefName":"main","viewerCanEnableAutoMerge":true,"autoMergeRequest":null,
            "latestReviews":{"nodes":[{"state":"APPROVED"}]},"reviewThreads":{"nodes":[{"isResolved":true}]},
            "commits":{"totalCount":1,"nodes":[{"commit":{"messageHeadline":"Cap the exponent","statusCheckRollup":{"contexts":{"nodes":[
              {"__typename":"CheckRun","name":"build-and-test","status":"IN_PROGRESS","conclusion":null,"isRequired":true},
              {"__typename":"CheckRun","name":"review","status":"COMPLETED","conclusion":"SUCCESS","isRequired":false},
              {"__typename":"StatusContext","context":"ci/lint","state":"FAILURE","isRequired":false}]}}}}]}}}}}
            """
        let info = try MergeClient.parse(Data(json.utf8), repo: "o/r", number: 9)
        #expect(info.settings.allowed == [.squash, .rebase])
        #expect(info.settings.defaultMethod == .squash)
        #expect(info.onlyCommit == "Cap the exponent")
        #expect(info.status.checks.map(\.state) == [.pending, .passed, .failed])
        #expect(info.status.approvals == 1)
        #expect(info.assessment.blockers == [
            MergeBlocker(message: "1 required check still running: build-and-test.", blocking: true, autoMergeWaits: true),
            MergeBlocker(message: "1 check failing, not required: ci/lint.", blocking: false),
        ])
        #expect(info.offersAutoMerge)
    }

    // MARK: - Blockers

    @Test func cleanApprovedPRHasNoBlockers() {
        let status = MergeStatus(
            mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewDecision: "APPROVED", approvals: 1,
            checks: [MergeCheck(name: "build", state: .passed, isRequired: true)], baseRef: "main")
        let assessment = MergeAssessment(status)
        #expect(assessment.blockers.isEmpty)
        #expect(assessment.canMergeNow)
        #expect(!assessment.autoMergeCouldWait)
    }

    @Test func conflictsAndBehindBlockWithoutAutoMerge() {
        let dirty = MergeAssessment(MergeStatus(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", approvals: 1, baseRef: "main"))
        #expect(dirty.blockers.map(\.message) == ["It conflicts with main. Resolve the conflicts first."])
        #expect(!dirty.canMergeNow && !dirty.autoMergeCouldWait)

        let behind = MergeAssessment(MergeStatus(mergeable: "MERGEABLE", mergeStateStatus: "BEHIND", approvals: 1, baseRef: "main"))
        #expect(behind.blockers.map(\.message) == [
            "main has commits this branch lacks, and the branch must be up to date. Update it first."
        ])
        #expect(!behind.autoMergeCouldWait)
    }

    @Test func requiredReviewAndPendingChecksCanWaitForAutoMerge() {
        let status = MergeStatus(
            mergeable: "MERGEABLE", mergeStateStatus: "BLOCKED", reviewDecision: "REVIEW_REQUIRED",
            checks: [MergeCheck(name: "build", state: .pending, isRequired: nil)], unresolvedThreads: 2)
        let assessment = MergeAssessment(status)
        #expect(assessment.blockers.map(\.message) == [
            "1 required check still running: build.",
            "The branch requires an approving review, and none is in yet.",
            "2 review threads are unresolved.",
        ])
        #expect(assessment.autoMergeCouldWait)
    }

    @Test func changesRequestedAndUnexplainedBlocksStopTheMerge() {
        let requested = MergeAssessment(MergeStatus(mergeable: "MERGEABLE", mergeStateStatus: "BLOCKED", reviewDecision: "CHANGES_REQUESTED"))
        #expect(requested.blockers.map(\.message) == ["A reviewer requested changes, and the branch requires approval."])
        #expect(!requested.autoMergeCouldWait)

        let protected = MergeAssessment(MergeStatus(mergeable: "MERGEABLE", mergeStateStatus: "BLOCKED", approvals: 1))
        #expect(protected.blockers.count == 1)
        #expect(protected.blockers[0].message.hasPrefix("Branch protection blocks the merge"))
        #expect(!protected.canMergeNow)
    }

    @Test func optionalFailuresAndMissingApprovalOnlyWarn() {
        let status = MergeStatus(
            mergeable: "MERGEABLE", mergeStateStatus: "UNSTABLE",
            checks: [
                MergeCheck(name: "lint", state: .failed, isRequired: false),
                MergeCheck(name: "lint", state: .failed, isRequired: false),
            ])
        let assessment = MergeAssessment(status)
        #expect(assessment.canMergeNow)
        #expect(assessment.blockers.map(\.message) == [
            "1 check failing, not required: lint.", "No one approved it yet; the branch doesn't require it.",
        ])
    }

    @Test func draftsAndMergedPRsCannotMerge() {
        #expect(MergeAssessment(MergeStatus(state: "MERGED")).blockers.map(\.message) == ["It is already merged."])
        let draft = MergeAssessment(MergeStatus(isDraft: true, mergeable: "MERGEABLE", mergeStateStatus: "DRAFT", approvals: 1))
        #expect(draft.blockers.map(\.message) == ["It is a draft. Mark it ready for review first."])
    }

    // MARK: - gh arguments

    @Test func squashPassesItsMessageAndDeletesTheBranch() {
        let request = MergeRequest(
            repo: "Acme/infra", number: 3631, method: .squash, subject: "Read GCS (#3631)", body: "", headOid: "abc")
        #expect(request.arguments == [
            "gh", "pr", "merge", "3631", "-R", "Acme/infra", "--squash", "--delete-branch",
            "--subject", "Read GCS (#3631)", "--body", "", "--match-head-commit", "abc",
        ])
        #expect(request.display == "gh pr merge 3631 -R Acme/infra --squash --delete-branch --subject 'Read GCS (#3631)' --body '' --match-head-commit abc")
    }

    @Test func mergeAndRebaseLeaveTheMessageToGitHub() {
        let request = MergeRequest(
            repo: "o/r", number: 1, method: .rebase, deleteBranch: false, subject: "ignored", body: "ignored")
        #expect(request.arguments == ["gh", "pr", "merge", "1", "-R", "o/r", "--rebase"])
        var merge = request
        merge.method = .merge
        merge.deleteBranch = true
        #expect(merge.arguments == ["gh", "pr", "merge", "1", "-R", "o/r", "--merge", "--delete-branch"])
    }

    @Test func autoMergeDropsBranchDeletionAndNeverUsesAdmin() {
        let request = MergeRequest(repo: "o/r", number: 2, method: .squash, subject: "T (#2)", body: nil, auto: true)
        #expect(request.arguments == ["gh", "pr", "merge", "2", "-R", "o/r", "--squash", "--auto", "--subject", "T (#2)"])
        for method in MergeMethod.allCases {
            for auto in [false, true] {
                #expect(!MergeRequest(repo: "o/r", number: 2, method: method, auto: auto).arguments.contains("--admin"))
            }
        }
    }

    // MARK: - Local cleanup

    @Test func cleanupOnlyTakesLGTMsOwnWorktrees() {
        let clone = "/Users/me/Dev/widgetLib"
        let own = "\(clone)/.claude/worktrees/prdesk-gcamp-cap"
        let worktrees = [
            WorktreeEntry(path: clone, branch: "main"),
            WorktreeEntry(path: own, branch: "gcamp/cap"),
            WorktreeEntry(path: "\(clone)/.claude/worktrees/bridge-1", branch: "gcamp/bridge"),
            WorktreeEntry(path: "/Users/me/Dev/widgetLib-wt", branch: "gcamp/other"),
        ]
        let found = LocalCleanup.candidates(branch: "gcamp/cap", clone: clone, worktrees: worktrees, upstreams: [:])
        #expect(found.map(\.worktree) == [own])
        #expect(found.first?.commands == [["git", "worktree", "remove", own], ["git", "branch", "-D", "gcamp/cap"]])
        for branch in ["main", "gcamp/bridge", "gcamp/other", "gcamp/none"] {
            #expect(LocalCleanup.candidates(branch: branch, clone: clone, worktrees: worktrees, upstreams: [:]).isEmpty)
        }
    }

    @Test func cleanupTakesQuickActionBranchesTrackingThePR() {
        let clone = "/Users/me/Dev/widgetLib"
        let worktrees = "/Users/me/Dev/widgetLib/.claude/worktrees"
        let entries = [
            WorktreeEntry(path: "\(clone)", branch: "gcamp/fix"),
            WorktreeEntry(path: "\(worktrees)/prdesk-gcamp-fix", branch: "lgtm/gcamp/fix"),
            WorktreeEntry(path: "\(worktrees)/prdesk-gcamp-fix-2", branch: "lgtm/gcamp/fix-2"),
            WorktreeEntry(path: "\(worktrees)/prdesk-gcamp-fix-3", branch: "lgtm/gcamp/fix-3"),
            WorktreeEntry(path: "\(worktrees)/prdesk-gcamp-fixer", branch: "lgtm/gcamp/fixer"),
            WorktreeEntry(path: "\(worktrees)/bridge-1", branch: "lgtm/gcamp/fix-4"),
        ]
        let upstreams = [
            "gcamp/fix": "origin/gcamp/fix", "lgtm/gcamp/fix": "origin/gcamp/fix", "lgtm/gcamp/fix-2": "origin/gcamp/fix",
            "lgtm/gcamp/fix-3": "origin/main", "lgtm/gcamp/fixer": "origin/gcamp/fix", "lgtm/gcamp/fix-4": "origin/gcamp/fix",
        ]
        let found = LocalCleanup.candidates(branch: "gcamp/fix", clone: clone, worktrees: entries, upstreams: upstreams)
        #expect(found.map(\.branch) == ["lgtm/gcamp/fix", "lgtm/gcamp/fix-2"])
        #expect(found.last?.commands.last == ["git", "branch", "-D", "lgtm/gcamp/fix-2"])
    }

    // MARK: - Action bar

    @Test func actionBarOffersMergeLoudlyOnlyWhenReady() {
        let pr = RemotePR(
            repo: "o/r", number: 3, title: "T", url: URL(string: "https://github.com/o/r/pull/3")!, headRef: "b",
            isDraft: false, section: .readyToMerge, updatedAt: .now, baseRef: "main")
        var conversation = PRConversation(
            url: "", updatedAt: .now, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE",
            mergeStateStatus: "CLEAN", reviewDecision: "APPROVED")
        conversation.reviewers = [ReviewerVerdict(reviewer: GitHubActor(login: "a", isBot: false), verdict: "APPROVED")]
        let ready = MergeOffer(pr: pr, conversation: conversation)
        #expect(ready?.ready == true)
        #expect(ready?.summary == "Ready to merge")

        var awaiting = pr
        awaiting.section = .awaitingReview
        conversation.reviewDecision = nil
        conversation.reviewers = []
        let offer = MergeOffer(pr: awaiting, conversation: conversation)
        #expect(offer?.ready == false)
        #expect(offer?.summary == "No one approved it yet; the branch doesn't require it.")

        conversation.mergeStateStatus = "BEHIND"
        #expect(MergeOffer(pr: awaiting, conversation: conversation) == nil)
        #expect(MergeOffer(pr: pr, conversation: nil) == nil)
    }

    // MARK: - Recent merges

    @Test func recentMergesSkipNonPRHitsNewestFirst() throws {
        let json = """
            {"data":{"search":{"nodes":[{},
            {"number":1358,"title":"Route fetches","url":"https://github.com/o/r/pull/1358","headRefName":"gcamp/proxy",
             "mergedAt":"2026-12-06T15:56:07Z","repository":{"nameWithOwner":"o/r"}},
            {"number":1495,"title":"Build providers","url":"https://github.com/o/d/pull/1495","headRefName":"gcamp/feeds",
             "mergedAt":"2026-12-07T16:15:00Z","repository":{"nameWithOwner":"o/d"}}]}}}
            """
        let merged = try RecentMerges.parse(Data(json.utf8))
        #expect(merged.map(\.id) == ["o/d#1495", "o/r#1358"])
        #expect(merged.first?.pr.headRef == "gcamp/feeds")
    }
}
