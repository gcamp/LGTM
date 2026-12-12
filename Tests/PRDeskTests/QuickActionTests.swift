import Foundation
import Testing
@testable import PRDesk

struct QuickActionTests {
    private let pr = RemotePR(
        repo: "Acme/widgetLib", number: 16317, title: "Drop legacy endpoints",
        url: URL(string: "https://github.com/Acme/widgetLib/pull/16317")!, headRef: "gcamp/get-only", isDraft: true,
        section: .draft, updatedAt: .now, baseRef: "main", checksFailed: true)

    private let trial = LocalTrial(
        id: "widgetLib-gcamp-lint", repoPath: "/Users/me/Dev/widgetLib", worktreePath: "/Users/me/Dev/widgetLib/wt",
        branch: "gcamp/lint", baseRef: "origin/main", title: "Lint null compares", body: "", createdAt: .now)

    private let project = ProjectBrief(
        id: "get-only", name: "GET-only recipes", notesPath: "/Users/me/.prdesk/projects/get-only/NOTES.md",
        notes: "Legacy endpoints never ship in prod.")

    @Test func availabilityFollowsThePRState() {
        let subject = QuickActionSubject.pullRequest(pr)
        let available = QuickAction.allCases.filter { $0.isAvailable(for: subject, inProject: false) }
        #expect(available == [.fixCI, .custom])

        var conflicted = pr
        conflicted.checksFailed = false
        conflicted.hasConflicts = true
        conflicted.hasReviewFeedback = true
        let other = QuickAction.allCases.filter { $0.isAvailable(for: .pullRequest(conflicted), inProject: true) }
        #expect(other == [.addressReviews, .updateBase, .continueProject, .custom])

        let trialActions = QuickAction.allCases.filter { $0.isAvailable(for: .trial(trial), inProject: false) }
        #expect(trialActions == [.custom])
    }

    @Test func fixCIPromptQuotesChecksRulesAndNotes() {
        let check = FailingCheck(
            name: "build-and-test", workflow: "Tests", state: "FAILURE",
            link: "https://github.com/Acme/widgetLib/actions/runs/1/job/42", jobId: "42", log: "[  FAILED  ] Walk")
        let prompt = QuickActionPrompt(action: .fixCI, subject: .pullRequest(pr), project: project, details: .failingChecks([check]))
        let text = prompt.text()
        #expect(text.hasPrefix("Quick action from PRDesk: Fix CI."))
        #expect(text.contains("- PR: #16317 https://github.com/Acme/widgetLib/pull/16317"))
        #expect(text.contains("- Branch: `gcamp/get-only`, base `main`"))
        #expect(text.contains("never amend, rebase, squash or force-push"))
        #expect(text.contains("git merge --ff-only origin/gcamp/get-only"))
        #expect(text.contains("plain `git push`"))
        #expect(text.contains("### Tests / build-and-test — FAILURE\nhttps://github.com/Acme/widgetLib/actions/runs/1/job/42 (job 42)"))
        #expect(text.contains("```text\n[  FAILED  ] Walk\n```"))
        #expect(text.contains("Its notes are in /Users/me/.prdesk/projects/get-only/NOTES.md"))
        #expect(text.hasSuffix("## Project notes (/Users/me/.prdesk/projects/get-only/NOTES.md)\n\nLegacy endpoints never ship in prod."))
    }

    @Test func promptWithoutProjectLeavesNotesOut() {
        let text = QuickActionPrompt(action: .updateBase, subject: .pullRequest(pr)).text()
        #expect(!text.contains("Project"))
        #expect(!text.contains("NOTES.md"))
        #expect(text.contains("git merge origin/main"))
        #expect(text.contains("Never force-push"))
    }

    @Test func reviewPromptSeparatesBotsFromHumans() {
        var feedback = ReviewFeedback()
        feedback.threads = [ReviewThread(
            path: "a.cpp", line: 83, isOutdated: false,
            comments: [FeedbackComment(author: "github-actions", isBot: true, body: "Nit:\ndrop it", url: "u1")])]
        feedback.reviews = [.init(state: "COMMENTED", comment: FeedbackComment(author: "juan", isBot: false, body: "Why?", url: "u2"))]
        let text = QuickActionPrompt(action: .addressReviews, subject: .pullRequest(pr), details: .feedback(feedback)).text()
        #expect(text.contains("you may reply to bot comments"))
        #expect(text.contains("Never post a reply, comment or review addressed to a human"))
        #expect(text.contains("draft reply for each human comment"))
        #expect(text.contains("### a.cpp:83\n- @github-actions (bot) u1\n  > Nit:\n  > drop it"))
        #expect(text.contains("## Reviews\n\n- @juan (human, COMMENTED) u2\n  > Why?"))
    }

    @Test func trialPromptNeverPushes() {
        let text = QuickActionPrompt(action: .custom, subject: .trial(trial)).text(instructions: "  Rename the flag.  ")
        #expect(text.contains("- Trial: `widgetLib-gcamp-lint`"))
        #expect(text.contains("don't push and don't open a PR"))
        #expect(!text.contains("git push"))
        #expect(text.contains("## Task\n\nRename the flag."))
    }

    @Test func parsesReviewFeedbackAndDropsResolvedThreads() throws {
        let json = """
            {"data":{"repository":{"pullRequest":{
              "reviewThreads":{"nodes":[
                {"isResolved":false,"isOutdated":true,"path":"a.cpp","line":null,
                 "comments":{"nodes":[{"author":{"login":"renovate[bot]"},"body":"x","url":"u"}]}},
                {"isResolved":true,"isOutdated":false,"path":"b.cpp","line":3,"comments":{"nodes":[]}}]},
              "reviews":{"nodes":[{"author":{"login":"juan","__typename":"User"},"state":"APPROVED","body":" ","url":"r"}]},
              "comments":{"nodes":[{"author":null,"body":"hi","url":"c"}]}}}}}
            """
        let feedback = try QuickActionGathering.parseFeedback(Data(json.utf8))
        #expect(feedback.threads.map(\.path) == ["a.cpp"])
        #expect(feedback.threads[0].comments[0].isBot)
        #expect(feedback.reviews.isEmpty)
        #expect(feedback.comments.map(\.author) == ["ghost"])
    }

    @Test func readsJobIdsFromCheckLinks() {
        #expect(QuickActionGathering.jobId(fromCheckLink: "https://github.com/o/r/actions/runs/474/job/1455") == "1455")
        #expect(QuickActionGathering.jobId(fromCheckLink: "https://circleci.com/gh/o/r/12") == nil)
    }

    @Test func condensesJobLogs() {
        var raw = ["build\tUNKNOWN STEP\t2026-12-05T04:31:25.4592507Z \u{1B}[36;1mstart\u{1B}[0m"]
        raw.append("build\tUNKNOWN STEP\t2026-12-05T04:31:26.0000000Z [  FAILED  ] Walk")
        raw.append("build\tUNKNOWN STEP\t2026-12-05T04:31:26.0000000Z [  FAILED  ] Walk")
        raw += (0..<JobLog.tailLines).map { "build\tstep\t2026-12-05T04:40:00.0000000Z line \($0)" }
        raw.append("build\tstep\t2026-12-05T04:46:12.0942104Z Post job cleanup.")
        raw.append("build\tstep\t2026-12-05T04:46:13.0000000Z cleanup noise")
        let lines = JobLog.condense(raw.joined(separator: "\n")).components(separatedBy: "\n")
        #expect(lines[0] == "[3 earlier lines omitted]")
        #expect(lines[1] == "[error-looking lines among them:]")
        #expect(lines[2] == "[  FAILED  ] Walk")
        #expect(lines[3] == "[last 300 lines:]")
        #expect(lines[4] == "line 0")
        #expect(lines.last == "line 299")
        #expect(JobLog.condense("a\tb\t2026-12-05T04:31:25Z \u{1B}[36;1mhello\u{1B}[0m") == "hello")
        #expect(JobLog.condense("a\tb\t2026-12-05T04:31:25Z ^[[36;1mgh^[[0m") == "gh")
        #expect(!JobLog.looksLikeError("  LOG_FAILED_ASSERTS_TO: /tmp/x.log"))
        #expect(!JobLog.looksLikeError("##[group]Run echo error: no"))
    }

    @Test func parsesPorcelainWorktrees() {
        let porcelain = """
            worktree /Users/me/Dev/repo
            HEAD 1111
            branch refs/heads/main

            worktree /Users/me/Dev/repo/.claude/worktrees/fix
            HEAD 2222
            branch refs/heads/gcamp/fix

            worktree /Users/me/Dev/repo/.claude/worktrees/detached
            HEAD 3333
            detached

            """
        let entries = WorktreePlanner.parse(porcelain: porcelain)
        #expect(entries == [
            WorktreeEntry(path: "/Users/me/Dev/repo", branch: "main"),
            WorktreeEntry(path: "/Users/me/Dev/repo/.claude/worktrees/fix", branch: "gcamp/fix"),
            WorktreeEntry(path: "/Users/me/Dev/repo/.claude/worktrees/detached", branch: nil),
        ])
    }

    @Test func plansTheWorkingDirectory() {
        let clone = "/r"
        let main = WorktreeEntry(path: clone, branch: "gcamp/fix")
        let linked = WorktreeEntry(path: "/r/.claude/worktrees/fix", branch: "gcamp/fix")
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: clone, worktrees: [main, linked], localBranchExists: true, occupied: [])
            == .existing("/r/.claude/worktrees/fix"))
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: clone, worktrees: [main], localBranchExists: true, occupied: [])
            == .existing(clone))

        let onMain = [WorktreeEntry(path: clone, branch: "main")]
        #expect(WorktreePlanner.plan(branch: "gcamp/fix ci", clone: clone, worktrees: onMain, localBranchExists: false, occupied: [])
            == .create(path: "/r/.claude/worktrees/prdesk-gcamp-fix-ci", branch: "gcamp/fix ci", fromRemote: true))
        let occupied: Set<String> = ["/r/.claude/worktrees/prdesk-gcamp-fix", "/r/.claude/worktrees/prdesk-gcamp-fix-2"]
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: clone, worktrees: onMain, localBranchExists: true, occupied: occupied)
            == .create(path: "/r/.claude/worktrees/prdesk-gcamp-fix-3", branch: "gcamp/fix", fromRemote: false))
    }

    @Test func idleCountsAsFinishedOnlyAfterTheStartupGrace() {
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(QuickActionRunner.phase(for: .idle, startedAt: start, now: start.addingTimeInterval(3)) == .working)
        #expect(QuickActionRunner.phase(for: .idle, startedAt: start, now: start.addingTimeInterval(30)) == .finished)
        #expect(QuickActionRunner.phase(for: .gone, startedAt: start, now: start) == .ended)
    }

    @Test func recordsASessionOnceInItsProject() {
        let project = Project(id: "get-only", name: "GET-only", createdAt: .now)
        let other = Project(id: "other", name: "Other", createdAt: .now)
        let once = ProjectMembership.adding(session: "s1", to: "get-only", in: [project, other])
        let twice = ProjectMembership.adding(session: "s1", to: "get-only", in: once)
        #expect(twice.map(\.sessionIds) == [["s1"], []])
    }

    @Test func confinesASessionStartedAtTheCloneToItsWorktree() {
        let clone = "/r"
        let worktree = "/r/.claude/worktrees/prdesk-fix"
        let text = BackgroundSessions.confining("Fix it.", to: worktree, branch: "gcamp/fix", clone: clone)
        #expect(text.hasPrefix("Work only in the worktree at \(worktree) (branch gcamp/fix); `cd` there"))
        #expect(text.hasSuffix("\n\nFix it."))
        #expect(BackgroundSessions.confining("Fix it.", to: clone, branch: "gcamp/fix", clone: clone) == "Fix it.")
    }
}
