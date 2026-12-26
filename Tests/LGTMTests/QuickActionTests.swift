import Foundation
import Testing
@testable import LGTMApp

struct QuickActionTests {
    private let pr = RemotePR(
        repo: "Acme/widgetLib", number: 16317, title: "Drop legacy endpoints",
        url: URL(string: "https://github.com/Acme/widgetLib/pull/16317")!, headRef: "gcamp/get-only", isDraft: true,
        section: .draft, updatedAt: .now, baseRef: "main", checksFailed: true)

    private let trial = LocalTrial(
        id: "widgetLib-gcamp-lint", repoPath: "/Users/me/Dev/widgetLib", worktreePath: "/Users/me/Dev/widgetLib/wt",
        branch: "gcamp/lint", baseRef: "origin/main", title: "Lint null compares", body: "", createdAt: .now)

    private let project = ProjectBrief(
        id: "get-only", name: "GET-only recipes", notesPath: "/Users/me/Library/Application Support/LGTM/Projects/get-only/NOTES.md",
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
        #expect(other == [.addressReviews, .updateBase, .rebase, .continueProject, .custom])

        let trialActions = QuickAction.allCases.filter { $0.isAvailable(for: .trial(trial), inProject: false) }
        #expect(trialActions == [.custom])

        var ready = pr
        ready.isDraft = false
        ready.section = .readyToMerge
        ready.checksFailed = false
        #expect(QuickAction.allCases.filter { $0.isAvailable(for: .pullRequest(ready), inProject: false) } == [.deploy, .custom])
    }

    @Test func deployPromptFindsTheDeployAndChecksIt() {
        let text = QuickActionPrompt(action: .deploy, subject: .pullRequest(pr)).text()
        #expect(text.hasPrefix("Quick action from LGTM: Deploy."))
        #expect(text.contains("`terraform apply`"))
        #expect(text.contains("gh pr view 16317 -R Acme/widgetLib"))
        #expect(text.contains("Look for errors"))
    }

    @Test func fixCIPromptQuotesChecksRulesAndNotes() {
        let check = FailingCheck(
            name: "build-and-test", workflow: "Tests", state: "FAILURE",
            link: "https://github.com/Acme/widgetLib/actions/runs/1/job/42", jobId: "42", log: "[  FAILED  ] Walk")
        let prompt = QuickActionPrompt(action: .fixCI, subject: .pullRequest(pr), project: project, details: .failingChecks([check]))
        let text = prompt.text()
        #expect(text.hasPrefix("Quick action from LGTM: Fix CI."))
        #expect(text.contains("- PR: #16317 https://github.com/Acme/widgetLib/pull/16317"))
        #expect(text.contains("- Branch: `gcamp/get-only`, base `main`"))
        #expect(text.contains("never amend, rebase, squash or force-push"))
        #expect(text.contains("git merge --ff-only origin/gcamp/get-only"))
        #expect(text.contains("plain `git push`"))
        #expect(text.contains("### Tests / build-and-test — FAILURE\nhttps://github.com/Acme/widgetLib/actions/runs/1/job/42 (job 42)"))
        #expect(text.contains("```text\n[  FAILED  ] Walk\n```"))
        #expect(text.contains("Its notes are in /Users/me/Library/Application Support/LGTM/Projects/get-only/NOTES.md"))
        #expect(text.hasSuffix("## Project notes (/Users/me/Library/Application Support/LGTM/Projects/get-only/NOTES.md)\n\nLegacy endpoints never ship in prod."))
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
            id: "PRRT_1", path: "a.cpp", line: 83, isOutdated: false,
            comments: [FeedbackComment(author: "github-actions", isBot: true, body: "Nit:\ndrop it", url: "u1")])]
        feedback.reviews = [.init(state: "COMMENTED", comment: FeedbackComment(author: "juan", isBot: false, body: "Why?", url: "u2"))]
        let text = QuickActionPrompt(action: .addressReviews, subject: .pullRequest(pr), details: .feedback(feedback)).text()
        #expect(text.contains("you may reply to bot comments"))
        #expect(text.contains("Never post a reply, comment or review addressed to a human"))
        #expect(text.contains("draft reply for each human comment"))
        #expect(text.contains("### a.cpp:83 — bot thread `PRRT_1`\n- @github-actions (bot) u1\n  > Nit:\n  > drop it"))
        #expect(text.contains("## Reviews\n\n- @juan (human, COMMENTED) u2\n  > Why?"))
    }

    @Test func reviewPromptResolvesOnlyBotThreads() {
        let bot = FeedbackComment(author: "review-bot", isBot: true, body: "Nit", url: "u1")
        let mine = FeedbackComment(author: "me", isBot: false, isViewer: true, body: "Fixed", url: "u2")
        let human = FeedbackComment(author: "juan", isBot: false, body: "Agreed", url: "u3")
        var feedback = ReviewFeedback()
        feedback.threads = [[bot, mine], [bot, human], [human, bot], [mine, bot]].enumerated().map { index, comments in
            ReviewThread(id: "PRRT_\(index)", path: "a.cpp", line: index, isOutdated: false, comments: comments)
        }
        #expect(feedback.threads.map(\.isBotThread) == [true, false, false, false])
        let text = QuickActionPrompt(action: .addressReviews, subject: .pullRequest(pr), details: .feedback(feedback)).text()
        #expect(text.contains("resolveReviewThread(input: {threadId: $thread})"))
        #expect(text.contains("-f thread=<thread id>`"))
        #expect(text.contains("### a.cpp:0 — bot thread `PRRT_0`"))
        #expect(!text.contains("PRRT_1") && !text.contains("PRRT_2") && !text.contains("PRRT_3"))
    }

    @Test func trialPromptNeverPushes() {
        let text = QuickActionPrompt(action: .custom, subject: .trial(trial)).text(instructions: "  Rename the flag.  ")
        #expect(text.contains("- Trial: `widgetLib-gcamp-lint`"))
        #expect(text.contains("don't push and don't open a PR"))
        #expect(!text.contains("git push"))
        #expect(text.contains("## Task\n\nRename the flag."))
    }

    @Test func smartPublishPromptListsEveryPRAndTheInstructions() {
        var stacked = pr
        stacked.number = 16318
        stacked.url = URL(string: "https://github.com/Acme/widgetLib/pull/16318")!
        stacked.headRef = "gcamp/get-only-2"
        stacked.baseRef = "gcamp/get-only"
        let prompt = SmartPublishPrompt(pullRequests: [pr, stacked])
        let text = prompt.text(instructions: "  Mention the rollout.  ")
        #expect(text.hasPrefix("Smart Publish from LGTM: the user just published these 2 PRs together."))
        #expect(text.contains("- Acme/widgetLib#16318 https://github.com/Acme/widgetLib/pull/16318 “Drop legacy endpoints”: `gcamp/get-only-2` into `gcamp/get-only`"))
        #expect(text.contains("gh pr edit <number> -R <owner/repo> --body-file"))
        #expect(text.hasSuffix("\n\nMention the rollout."))
        #expect(!prompt.text().contains("## The user's instructions"))
        #expect(text.contains("don't mention LGTM, trials") && !text.contains("group's name"))
        #expect(SmartPublishPrompt(pullRequests: [pr, stacked], goal: "Audit").text().contains("don't quote the group's name"))
        #expect(!QuickAction.smartPublish.isAvailable(for: .pullRequest(pr), inProject: true))
    }

    @Test func smartDeployPromptListsEveryPRItsCloneAndWhatIsLeftOut() {
        var ready = pr
        ready.section = .readyToMerge
        ready.headOid = "abc123"
        var infra = ready
        infra.repo = "Acme/infra"
        infra.number = 7
        var conflicted = ready
        conflicted.number = 8
        conflicted.hasConflicts = true
        let prompt = SmartDeployPrompt(
            pullRequests: [ready, infra], clones: ["Acme/widgetLib": "/dev/widgetLib", "Acme/infra": "/dev/infra"],
            leftOut: [.pullRequest(conflicted), .trial(trial)], goal: "GET only", project: project)
        let text = prompt.text(instructions: " Infra first. ")
        #expect(text.hasPrefix("Smart Deploy from LGTM: deploy these 2 PRs, which ship together as “GET only”."))
        #expect(text.contains("“Drop legacy endpoints”: `gcamp/get-only` into `main`, at `abc123`"))
        #expect(text.contains("- Clone of Acme/infra: /dev/infra\n- Clone of Acme/widgetLib: /dev/widgetLib"))
        #expect(text.contains("don't deploy them:\n\n- Acme/widgetLib#8 “Drop legacy endpoints”: Conflicts\n- Trial `widgetLib-gcamp-lint`"))
        #expect(text.contains("never with admin override"))
        #expect(text.contains("\n\nInfra first.\n\n## Project notes ("))
        #expect(!SmartDeployPrompt(pullRequests: [ready, infra], clones: [:]).text().contains("not ready"))
        #expect(!QuickAction.smartDeploy.isAvailable(for: .pullRequest(ready), inProject: true))
    }

    @Test func aRunShowsOnEveryPRItCovers() {
        let targets = [1, 2, 3].map { ReviewTarget.pullRequest(PullRequestRef(repo: "o/r", number: $0)) }
        let run = QuickActionRun(
            jobId: "a", sessionId: nil, action: .smartDeploy, target: targets[0], title: "", url: nil, directory: "/r",
            startedAt: .now, phase: .working, alsoTargets: [targets[1]])
        #expect(targets.map(run.covers) == [true, true, false])
    }

    @Test func parsesReviewFeedbackAndDropsResolvedThreads() throws {
        let json = """
            {"data":{"repository":{"pullRequest":{
              "reviewThreads":{"nodes":[
                {"id":"PRRT_1","isResolved":false,"isOutdated":true,"path":"a.cpp","line":null,
                 "comments":{"nodes":[{"author":{"login":"renovate[bot]"},"body":"x","url":"u"},{"author":{"login":"me","__typename":"User"},"viewerDidAuthor":true,"body":"y","url":"v"}]}},
                {"id":"PRRT_2","isResolved":true,"isOutdated":false,"path":"b.cpp","line":3,"comments":{"nodes":[]}}]},
              "reviews":{"nodes":[{"author":{"login":"juan","__typename":"User"},"state":"APPROVED","body":" ","url":"r"}]},
              "comments":{"nodes":[{"author":null,"body":"hi","url":"c"}]}}}}}
            """
        let feedback = try QuickActionGathering.parseFeedback(Data(json.utf8))
        #expect(feedback.threads.map(\.path) == ["a.cpp"])
        #expect(feedback.threads[0].id == "PRRT_1")
        #expect(feedback.threads[0].comments.map(\.isBot) == [true, false])
        #expect(feedback.threads[0].comments.map(\.isViewer) == [false, true])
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

    @Test func reusesACleanWorktreeOnTheBranch() {
        let linked = WorktreeEntry(path: "/r/.claude/worktrees/agent-1", branch: "gcamp/fix")
        let state = CloneState(worktrees: [WorktreeEntry(path: "/r", branch: "main"), linked])
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: "/r", state: state, pushesToOrigin: true)
            == .existing(path: linked.path, branch: "gcamp/fix"))
    }

    @Test func branchesOffOriginWhenTheBranchsWorktreeIsDirtyLockedOrTheMainCheckout() {
        let foreign = WorktreeEntry(path: "/r/.claude/worktrees/agent-1", branch: "gcamp/fix")
        let expected = WorkingDirectory.create(
            path: "/r/.claude/worktrees/lgtm-gcamp-fix", branch: "lgtm/gcamp/fix", upstream: "gcamp/fix")
        let dirty = CloneState(worktrees: [WorktreeEntry(path: "/r", branch: "main"), foreign], dirty: [foreign.path])
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: "/r", state: dirty, pushesToOrigin: true) == expected)

        var locked = foreign
        locked.locked = true
        let lockedState = CloneState(worktrees: [WorktreeEntry(path: "/r", branch: "main"), locked])
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: "/r", state: lockedState, pushesToOrigin: true) == expected)

        let onMain = CloneState(worktrees: [WorktreeEntry(path: "/r", branch: "gcamp/fix")])
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: "/r", state: onMain, pushesToOrigin: true) == expected)
    }

    @Test func skipsTakenPathsAndBranchesForANewOwnWorktree() {
        var state = CloneState(worktrees: [WorktreeEntry(path: "/r", branch: "gcamp/fix")])
        state.occupied = ["/r/.claude/worktrees/lgtm-gcamp-fix"]
        state.branches = ["gcamp/fix": "origin/gcamp/fix", "lgtm/gcamp/fix-2": ""]
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: "/r", state: state, pushesToOrigin: true)
            == .create(path: "/r/.claude/worktrees/lgtm-gcamp-fix-3", branch: "lgtm/gcamp/fix-3", upstream: "gcamp/fix"))
    }

    @Test func reusesItsOwnCleanWorktreeForThePR() {
        let foreign = WorktreeEntry(path: "/r/.claude/worktrees/agent-1", branch: "gcamp/fix")
        let own = WorktreeEntry(path: "/r/.claude/worktrees/lgtm-gcamp-fix-2", branch: "lgtm/gcamp/fix-2")
        let otherPR = WorktreeEntry(path: "/r/.claude/worktrees/lgtm-gcamp-fix", branch: "lgtm/gcamp/fix")
        let worktrees = [WorktreeEntry(path: "/r", branch: "main"), otherPR, foreign, own]
        var state = CloneState(worktrees: worktrees, dirty: [foreign.path])
        state.branches = ["lgtm/gcamp/fix": "origin/gcamp/other", "lgtm/gcamp/fix-2": "origin/gcamp/fix"]
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: "/r", state: state, pushesToOrigin: true)
            == .existing(path: own.path, branch: "lgtm/gcamp/fix-2"))

        state.dirty.insert(own.path)
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: "/r", state: state, pushesToOrigin: true)
            == .create(path: "/r/.claude/worktrees/lgtm-gcamp-fix-3", branch: "lgtm/gcamp/fix-3", upstream: "gcamp/fix"))
    }

    @Test func createsAWorktreeOnTheBranchWhenNoneHasIt() {
        let state = CloneState(worktrees: [WorktreeEntry(path: "/r", branch: "main")])
        #expect(WorktreePlanner.plan(branch: "gcamp/fix ci", clone: "/r", state: state, pushesToOrigin: true)
            == .create(path: "/r/.claude/worktrees/lgtm-gcamp-fix-ci", branch: "gcamp/fix ci", upstream: "gcamp/fix ci"))
        var local = state
        local.branches = ["gcamp/fix": ""]
        local.occupied = ["/r/.claude/worktrees/lgtm-gcamp-fix"]
        #expect(WorktreePlanner.plan(branch: "gcamp/fix", clone: "/r", state: local, pushesToOrigin: true)
            == .create(path: "/r/.claude/worktrees/lgtm-gcamp-fix-2", branch: "gcamp/fix", upstream: nil))
    }

    @Test func trialsKeepTheirCheckoutEvenWhenDirty() {
        let worktree = WorktreeEntry(path: "/r/wt", branch: "gcamp/lint")
        let state = CloneState(worktrees: [WorktreeEntry(path: "/r", branch: "main"), worktree], dirty: [worktree.path])
        #expect(WorktreePlanner.plan(branch: "gcamp/lint", clone: "/r", state: state, pushesToOrigin: false)
            == .existing(path: "/r/wt", branch: "gcamp/lint"))
        let onMain = CloneState(worktrees: [WorktreeEntry(path: "/r", branch: "gcamp/lint")])
        #expect(WorktreePlanner.plan(branch: "gcamp/lint", clone: "/r", state: onMain, pushesToOrigin: false)
            == .existing(path: "/r", branch: "gcamp/lint"))
    }

    @Test func ownBranchPromptPushesToTheHeadAndMergesOnRejection() {
        var prompt = QuickActionPrompt(action: .updateBase, subject: .pullRequest(pr), localBranch: "lgtm/gcamp/get-only")
        let text = prompt.text()
        #expect(prompt.pushCommand == "git push origin HEAD:gcamp/get-only")
        #expect(text.contains("push with `git push origin HEAD:gcamp/get-only`, never a plain `git push`"))
        #expect(text.contains("if the push is rejected, run `git fetch origin && git merge origin/gcamp/get-only`"))
        #expect(text.contains("git merge --ff-only origin/gcamp/get-only"))
        prompt.localBranch = "gcamp/get-only"
        #expect(prompt.pushCommand == "git push")
        #expect(!prompt.text().contains("HEAD:"))
    }

    @Test func rebasePromptAllowsOnlyALeasedForcePush() {
        var prompt = QuickActionPrompt(action: .rebase, subject: .pullRequest(pr))
        var text = prompt.text()
        #expect(text.contains("git rebase origin/main"))
        #expect(text.contains("gh pr list -R Acme/widgetLib --base gcamp/get-only --state open"))
        #expect(text.contains("Push with `git push --force-with-lease`"))
        #expect(!text.contains("never amend, rebase, squash or force-push"))
        prompt.localBranch = "lgtm/gcamp/get-only"
        text = prompt.text()
        #expect(text.contains("`git push --force-with-lease=gcamp/get-only:origin/gcamp/get-only origin HEAD:gcamp/get-only`"))
    }

    /// On a throwaway repo: a foreign dirty worktree on the PR branch gets an lgtm/ worktree tracking origin.
    @Test func automaticCleanupRequiresConfirmedClosureAndExclusiveBranch() {
        func head(_ state: String, branch: String = "fix", fork: Bool = false, open: Int = 0) -> String? {
            let response = ClosedPRCleanup(repository: .init(
                pullRequest: .init(state: state, headRefName: branch, headRefOid: "abc", isCrossRepository: fork),
                pullRequests: .init(totalCount: open)))
            return response.confirmedHead(branch: "fix")
        }
        #expect(head("MERGED") == "abc")
        #expect(head("CLOSED") == "abc")
        #expect(head("OPEN") == nil)
        #expect(head("MERGED", open: 1) == nil)
        #expect(head("CLOSED", fork: true) == nil)
        #expect(head("MERGED", branch: "renamed") == nil)
    }

    @Test func cleanupRechecksFilesAndKeepsBranches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cleanup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let clone = FilePaths.canonical(root.path)
        try await git(["init", "-q", "-b", "main"], in: clone)
        try "ignored.txt\n".write(toFile: clone + "/.gitignore", atomically: true, encoding: .utf8)
        try await git(["add", ".gitignore"], in: clone)
        try await git(["commit", "-qm", "base"], in: clone)
        let own = clone + "/.claude/worktrees/lgtm-test"
        try await git(["worktree", "add", "-qb", "test", own], in: clone)
        try await git(["worktree", "add", "-qb", "foreign", clone + "/.claude/worktrees/other"], in: clone)
        let (rows, failures) = await CleanupWorktree.scan([clone])
        #expect(failures == 0)
        #expect(rows.map(\.id) == [own])
        let row = try #require(rows.first)
        #expect(row.bytes != nil && row.date != nil)
        #expect(try await row.stillRemovable())
        for file in ["ignored.txt", "untracked.txt"] {
            let path = own + "/" + file
            try "keep".write(toFile: path, atomically: true, encoding: .utf8)
            #expect(try await !row.stillRemovable())
            try FileManager.default.removeItem(atPath: path)
        }
        try await git(["worktree", "lock", own], in: clone)
        #expect(try await !row.stillRemovable())
        try await git(["worktree", "unlock", own], in: clone)
        let other = clone + "/.claude/worktrees/lgtm-other"
        try await git(["worktree", "add", "-qb", "other", other], in: clone)
        let (batch, _) = await CleanupWorktree.scan([clone])
        #expect(batch.count == 2)
        let mismatch = await CleanupWorktree.remove([row], requiredHead: "wrong") { _ in false }
        #expect(mismatch.count == 1)
        #expect(FileManager.default.fileExists(atPath: own))
        let head = try await Shell.run(["git", "rev-parse", "HEAD"], in: own).trimmingCharacters(in: .whitespacesAndNewlines)
        let skipped = await CleanupWorktree.remove(batch, requiredHead: head) { $0.id == other }
        #expect(skipped.count == 1)
        #expect(FileManager.default.fileExists(atPath: other))
        #expect(!FileManager.default.fileExists(atPath: own))
        try await git(["show-ref", "--verify", "refs/heads/test"], in: clone)
        let (branches, errors) = await CleanupBranch.list([clone])
        #expect(errors == 0)
        #expect(branches.map(\.name) == ["test"])
    }

    @Test func materializesAnOwnWorktreeBesideADirtyForeignOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = root.appendingPathComponent("origin.git").path
        let clone = FilePaths.canonical(root.appendingPathComponent("clone").path)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await Shell.run(["git", "init", "-q", "--bare", "-b", "main", origin])
        try await Shell.run(["git", "clone", "-q", origin, clone])
        try await git(["commit", "-q", "--allow-empty", "-m", "base"], in: clone)
        try await git(["push", "-q", "origin", "HEAD:main", "HEAD:gcamp/fix"], in: clone)
        let foreign = "\(clone)/.claude/worktrees/agent-1"
        try await git(["worktree", "add", "-q", "--track", "-b", "gcamp/fix", foreign, "origin/gcamp/fix"], in: clone)
        try "dirty".write(toFile: "\(foreign)/tracked", atomically: true, encoding: .utf8)
        try await git(["add", "tracked"], in: foreign)

        let directory = try await Worktrees.resolveDirectory(branch: "gcamp/fix", clone: clone, pushesToOrigin: true)
        let own = "\(clone)/.claude/worktrees/lgtm-gcamp-fix"
        #expect(directory == .create(path: own, branch: "lgtm/gcamp/fix", upstream: "gcamp/fix"))
        #expect(try await Worktrees.materialize(directory, clone: clone) == own)
        let upstream = try await Shell.run(["git", "rev-parse", "--abbrev-ref", "@{upstream}"], in: own)
        #expect(upstream.trimmingCharacters(in: .whitespacesAndNewlines) == "origin/gcamp/fix")
        #expect(try await Shell.run(["git", "status", "--porcelain"], in: foreign).contains("A  tracked"))

        let again = try await Worktrees.resolveDirectory(branch: "gcamp/fix", clone: clone, pushesToOrigin: true)
        #expect(again == .existing(path: own, branch: "lgtm/gcamp/fix"))
    }

    @Test func parsesGitmodulesPaths() {
        let output = "submodule.Djinni.path\nSubmodules/djinni\0submodule.svgren/src.path\nSubmodules/svgren/src\0"
        #expect(WorktreeSubmodules.parse(output) == [
            SubmoduleEntry(name: "Djinni", path: "Submodules/djinni"),
            SubmoduleEntry(name: "svgren/src", path: "Submodules/svgren/src"),
        ])
    }

    /// The clone's cloned submodule is filled in a new worktree from the clone's own repo; the uncloned one is left alone.
    @Test func newWorktreeBorrowsTheClonesSubmodules() async throws {
        // Submodule clones ignore repo config, so local-path submodules need the setting from the environment.
        setenv("GIT_CONFIG_COUNT", "1", 1)
        setenv("GIT_CONFIG_KEY_0", "protocol.file.allow", 1)
        setenv("GIT_CONFIG_VALUE_0", "always", 1)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-sub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let clone = FilePaths.canonical(root.appendingPathComponent("clone").path)
        try FileManager.default.createDirectory(atPath: clone, withIntermediateDirectories: true)
        for name in ["lib", "big"] {
            let sub = root.appendingPathComponent(name).path
            try await Shell.run(["git", "init", "-q", "-b", "main", sub])
            try await git(["commit", "-q", "--allow-empty", "-m", name], in: sub)
        }
        try await Shell.run(["git", "init", "-q", "-b", "main", clone])
        for name in ["lib", "big"] {
            try await git(["submodule", "add", "-q", root.appendingPathComponent(name).path, "deps/\(name)"], in: clone)
        }
        try await git(["commit", "-q", "-m", "base"], in: clone)
        try await git(["submodule", "deinit", "-q", "-f", "deps/big"], in: clone)
        try FileManager.default.removeItem(atPath: "\(clone)/.git/modules/deps/big")
        try await git(["branch", "wt"], in: clone)

        let path = try await Worktrees.materialize(.create(path: "\(clone)/.claude/worktrees/wt", branch: "wt", upstream: nil), clone: clone)
        let status = try await Shell.run(["git", "submodule", "status"], in: path).split(separator: "\n")
        #expect(status.first { $0.contains("deps/lib") }?.first == " ")
        #expect(status.first { $0.contains("deps/big") }?.first == "-")
        let alternates = try String(contentsOfFile: "\(clone)/.git/worktrees/wt/modules/deps/lib/objects/info/alternates", encoding: .utf8)
        #expect(alternates.contains("\(clone)/.git/modules/deps/lib/objects"))
    }

    private func git(_ args: [String], in directory: String) async throws {
        try await Shell.run(["git", "-c", "user.name=t", "-c", "user.email=t@t"] + args, in: directory)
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
        let worktree = "/r/.claude/worktrees/lgtm-fix"
        let text = BackgroundSessions.confining("Fix it.", to: worktree, branch: "gcamp/fix", clone: clone)
        #expect(text.hasPrefix("Work only in the worktree at \(worktree) (branch gcamp/fix); `cd` there"))
        #expect(text.hasSuffix("\n\nFix it."))
        #expect(BackgroundSessions.confining("Fix it.", to: clone, branch: "gcamp/fix", clone: clone) == "Fix it.")
    }

    @Test func approvedPRSuggestsDeployOnceCIPasses() {
        var conversation = PRConversation(url: "u", updatedAt: .now, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE")
        conversation.reviewDecision = "APPROVED"
        #expect(ReviewWork(conversation: conversation, handleable: false).suggestions == [.deploy])

        conversation.unresolvedThreads = 2
        #expect(ReviewWork(conversation: conversation, handleable: false).suggestions == [.addressReviews, .deploy])

        conversation.checksState = "FAILURE"
        #expect(ReviewWork(conversation: conversation, handleable: false).suggestions == [.addressReviews, .fixCI])

        conversation.checksState = nil
        conversation.isDraft = true
        #expect(ReviewWork(conversation: conversation, handleable: false).suggestions == [.addressReviews])

        conversation.unresolvedThreads = 0
        #expect(!ReviewWork(conversation: conversation, handleable: false).isShown)
    }

    @Test func conflictsSuggestRebasingFirstAndHoldDeploy() {
        var conversation = PRConversation(url: "u", updatedAt: .now, viewer: "me", state: "OPEN", isDraft: false, mergeable: "CONFLICTING")
        conversation.reviewDecision = "APPROVED"
        conversation.checksState = "FAILURE"
        #expect(ReviewWork(conversation: conversation, handleable: false).suggestions == [.rebase, .fixCI])
    }
}
