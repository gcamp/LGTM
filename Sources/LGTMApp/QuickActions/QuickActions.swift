import Foundation

/// A one-click job that starts a new background Claude session on a PR or trial.
enum QuickAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case fixCI, addressReviews, updateBase, rebase, deploy, continueProject, custom
    /// Publishes several trials or drafts, then links their PRs to each other; started from the sidebar, never this menu.
    case smartPublish
    /// Deploys several ready PRs in the order they need; started from the sidebar or a group too.
    case smartDeploy
    /// Works on a project rather than a review; started from the project, never this menu.
    case newThread

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fixCI: "Fix CI"
        case .addressReviews: "Address Review Comments"
        case .updateBase: "Update with Base Branch"
        case .rebase: "Rebase and Fix Conflicts"
        case .deploy: "Deploy"
        case .continueProject: "Continue Project"
        case .custom: "Custom Prompt"
        case .smartPublish: "Smart Publish"
        case .smartDeploy: "Smart Deploy"
        case .newThread: "New Thread"
        }
    }

    /// Only the actions that take instructions open a window first.
    var menuTitle: String { takesInstructions ? "\(title)…" : title }

    var symbol: String {
        switch self {
        case .fixCI: "wrench.and.screwdriver"
        case .addressReviews: "text.bubble"
        case .updateBase: "arrow.triangle.merge"
        case .rebase: "arrow.triangle.branch"
        case .deploy, .smartDeploy: "paperplane"
        case .continueProject: "folder"
        case .custom: "text.cursor"
        case .smartPublish: "link"
        case .newThread: "square.and.pencil"
        }
    }

    var runningLabel: String {
        switch self {
        case .fixCI: "Fixing CI…"
        case .addressReviews: "Addressing comments…"
        case .updateBase: "Merging the base branch…"
        case .rebase: "Rebasing on the base branch…"
        case .deploy: "Deploying…"
        case .continueProject: "Continuing the project…"
        case .custom: "Running a custom prompt…"
        case .smartPublish: "Linking the published PRs…"
        case .newThread: "Working on the project…"
        case .smartDeploy: "Deploying the PRs together…"
        }
    }

    /// Whether the user types what Claude should do.
    var takesInstructions: Bool { self == .continueProject || self == .custom }

    func isAvailable(for subject: QuickActionSubject, inProject: Bool) -> Bool {
        switch self {
        case .fixCI: subject.pullRequest.map { $0.section == .ciFailing || $0.checksFailed } ?? false
        case .addressReviews: subject.pullRequest.map { $0.section == .changesRequested || $0.hasReviewFeedback } ?? false
        case .updateBase: subject.pullRequest.map { $0.hasConflicts || $0.isBehind } ?? false
        case .rebase: subject.pullRequest?.hasConflicts ?? false
        case .deploy: subject.pullRequest.map { !$0.isDraft } ?? false
        case .continueProject: inProject
        case .custom: true
        case .smartPublish, .smartDeploy, .newThread: false
        }
    }
}

/// What a quick action works on.
enum QuickActionSubject: Hashable, Sendable {
    case pullRequest(RemotePR)
    case trial(LocalTrial)

    var reviewTarget: ReviewTarget {
        switch self {
        case .pullRequest(let pr): pr.target
        case .trial(let trial): .trial(trial.id)
        }
    }

    var pullRequest: RemotePR? {
        if case .pullRequest(let pr) = self { return pr }
        return nil
    }

    var title: String {
        switch self {
        case .pullRequest(let pr): pr.title
        case .trial(let trial): trial.title
        }
    }

    var branch: String {
        switch self {
        case .pullRequest(let pr): pr.headRef
        case .trial(let trial): trial.branch
        }
    }

    /// The base as the prompt names it: a branch name for a PR, the trial's ref (e.g. "origin/main") for a trial.
    var base: String {
        switch self {
        case .pullRequest(let pr): pr.baseRef ?? "main"
        case .trial(let trial): trial.baseRef
        }
    }

    var url: URL? { pullRequest?.url }

    /// "widgetLib#123" or the trial's checkout name, for window titles and rows.
    var shortName: String {
        switch self {
        case .pullRequest(let pr): "\(pr.shortRepo)#\(pr.number)"
        case .trial(let trial): URL(fileURLWithPath: trial.repoPath).lastPathComponent
        }
    }
}

/// A failing CI check, with the condensed tail of its log for GitHub Actions jobs.
struct FailingCheck: Hashable, Sendable {
    var name: String
    var workflow: String
    var state: String
    var link: String?
    var jobId: String?
    var log: String?
}

struct FeedbackComment: Hashable, Sendable {
    var author: String
    var isBot: Bool
    var isViewer = false
    var body: String
    var url: String?
}

struct ReviewThread: Hashable, Sendable {
    var id: String
    var path: String
    var line: Int?
    var isOutdated: Bool
    var comments: [FeedbackComment]

    /// A bot opened it and nobody but bots and the user wrote in it, so Claude may resolve it.
    var isBotThread: Bool { comments.first?.isBot == true && comments.allSatisfy { $0.isBot || $0.isViewer } }
}

/// Unresolved threads, reviews with a body, and conversation comments on a PR.
struct ReviewFeedback: Hashable, Sendable {
    struct Review: Hashable, Sendable {
        var state: String
        var comment: FeedbackComment
    }

    var threads: [ReviewThread] = []
    var reviews: [Review] = []
    var comments: [FeedbackComment] = []

    var isEmpty: Bool { threads.isEmpty && reviews.isEmpty && comments.isEmpty }
}

enum QuickActionDetails: Hashable, Sendable {
    case none
    case failingChecks([FailingCheck])
    case feedback(ReviewFeedback)
}

/// The project a run joins, with its notes as they were when the prompt was built.
struct ProjectBrief: Hashable, Sendable {
    var id: ProjectID
    var name: String
    var notesPath: String
    var notes: String

    /// The line of a prompt's header that names the project.
    var headerLine: String {
        "- Project: `\(id)` (\(name)). Its notes are in \(notesPath), copied at the end: "
            + "read them first, and before finishing update that file with durable facts a later session needs "
            + "(decisions, gotchas, what is left), not a log of this run."
    }

    /// The notes as a prompt's last section.
    var section: String {
        let notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return "## Project notes (\(notesPath))\n\n\(notes.isEmpty ? "(empty so far)" : notes)"
    }
}

/// Builds the first message of a quick action's session.
struct QuickActionPrompt: Hashable, Sendable {
    static let maxBodyLength = 4000

    var action: QuickAction
    var subject: QuickActionSubject
    var project: ProjectBrief?
    var details: QuickActionDetails = .none
    /// The branch the session commits on when it isn't the PR's head, e.g. "lgtm/gcamp/fix".
    var localBranch: String?

    func text(instructions: String = "") -> String {
        var sections = [header, rules, "## Task\n\n\(task(instructions))"]
        if let detailSection { sections.append(detailSection) }
        if let project { sections.append(project.section) }
        return sections.joined(separator: "\n\n")
    }

    private var header: String {
        var lines = ["Quick action from LGTM: \(action.title)."]
        lines.append("")
        switch subject {
        case .pullRequest(let pr):
            lines.append("- Repo: \(pr.repo)")
            lines.append("- PR: #\(pr.number) \(pr.url.absoluteString) “\(pr.title)”")
            lines.append("- Branch: `\(pr.headRef)`, base `\(subject.base)`")
        case .trial(let trial):
            lines.append("- Repo: \(trial.repoPath)")
            lines.append("- Trial: `\(trial.id)` “\(trial.title)”, registered in LGTM (`lgtm trial update \(trial.id)` changes its title/body)")
            lines.append("- Branch: `\(trial.branch)`, base `\(trial.baseRef)`")
        }
        if let project { lines.append(project.headerLine) }
        return lines.joined(separator: "\n")
    }

    /// Whether the session commits on a branch other than the PR's head, so a plain `git push` would go elsewhere.
    private var pushesToOtherBranch: Bool {
        guard let pr = subject.pullRequest, let localBranch else { return false }
        return localBranch != pr.headRef
    }

    /// nil for a trial, which never pushes.
    var pushCommand: String? {
        guard let pr = subject.pullRequest else { return nil }
        return pushesToOtherBranch ? "git push origin HEAD:\(pr.headRef)" : "git push"
    }

    /// Rebasing rewrites the PR's branch, so its push replaces the remote one, and only as last fetched.
    var forcePushCommand: String? {
        guard let pr = subject.pullRequest else { return nil }
        return pushesToOtherBranch
            ? "git push --force-with-lease=\(pr.headRef):origin/\(pr.headRef) origin HEAD:\(pr.headRef)" : "git push --force-with-lease"
    }

    private var rules: String {
        if action == .rebase, case .pullRequest(let pr) = subject { return rebaseRules(pr) }
        var text = "The local-pr skill applies: add new commits on this branch only; never amend, rebase, squash or force-push."
        switch subject {
        case .pullRequest(let pr):
            text += " Start by bringing the branch up to date: `git fetch origin && git merge --ff-only origin/\(pr.headRef)`."
            if pushesToOtherBranch, let localBranch, let pushCommand {
                text += " This worktree is on `\(localBranch)`, \(AppName.display)'s own branch tracking `origin/\(pr.headRef)`:"
                text += " push with `\(pushCommand)`, never a plain `git push`."
                text += " Another session may also be working on this PR: if the push is rejected, run"
                text += " `git fetch origin && git merge origin/\(pr.headRef)` and push again."
            } else {
                text += " Push your commits with a plain `git push`."
            }
        case .trial:
            text += " This is a local trial: don't push and don't open a PR."
        }
        return text + " End with a short summary of what you changed and the commits."
    }

    /// The one action that rewrites the branch: everything else only adds commits.
    private func rebaseRules(_ pr: RemotePR) -> String {
        var text = "The local-pr skill applies, except that this action rebases the branch and force-pushes it; never amend or "
            + "squash its commits. Start by bringing the branch up to date: `git fetch origin && git merge --ff-only origin/\(pr.headRef)`."
        if pushesToOtherBranch, let localBranch {
            text += " This worktree is on `\(localBranch)`, \(AppName.display)'s own branch tracking `origin/\(pr.headRef)`."
        }
        if let forcePushCommand {
            text += " Push with `\(forcePushCommand)`, never a bare `--force`: if the lease is refused, someone else pushed; "
                + "stop and say so instead of overwriting their commits."
        }
        return text + " End with a short summary of what you changed and the commits."
    }

    private func task(_ instructions: String) -> String {
        let instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case .fixCI:
            let repo = subject.pullRequest?.repo ?? ""
            return """
                CI is failing on this PR. Diagnose each failing check below from its log (more with \
                `gh run view --job <job id> -R \(repo) --log-failed`), reproduce it locally where practical, and fix the \
                cause with new commits. Build and run the affected tests before pushing. If a failure is flaky or unrelated \
                to this branch, don't paper over it: say so in your final message.
                """
        case .addressReviews:
            return """
                Address the unresolved review feedback below with new commits, then push. A comment you disagree with \
                is a question to answer, not an order.

                Replies on GitHub: you may reply to bot comments (CI and review bots). Never post a reply, comment or \
                review addressed to a human. Instead, end your final message with a draft reply for each human comment, \
                under its URL, for the user to post.

                Resolve each thread marked "bot thread" below once it is settled: its fix is pushed, or you replied why \
                nothing changes. Replying doesn't resolve it, so also run \
                `gh api graphql -f query='\(ConversationMutation.resolveThread)' -f thread=<thread id>`. \
                Leave it open if it still needs the user's decision, and never resolve any other thread.
                """
        case .updateBase:
            return """
                Bring this branch up to date with `\(subject.base)` by merging, never rebasing: \
                `git fetch origin && git merge origin/\(subject.base)`. Resolve conflicts keeping the intent of both \
                sides, build and run the tests around the conflicted code, commit the merge, and push as described \
                above. Never force-push.
                """
        case .rebase:
            let repo = subject.pullRequest?.repo ?? ""
            return """
                This PR conflicts with `\(subject.base)`. First check whether other PRs are stacked on it: \
                `gh pr list -R \(repo) --base \(subject.branch) --state open`. If any are, don't rebase, since that would \
                make their branches conflict too: merge instead (`git merge origin/\(subject.base)`), resolve, commit the \
                merge and push without force.

                Otherwise rebase it: `git fetch origin && git rebase origin/\(subject.base)`. Resolve each conflict keeping \
                the intent of both sides; never drop a commit of this branch to make a conflict go away. When the rebase \
                is done, build and run the tests around the conflicted code, then force-push as described above.
                """
        case .deploy:
            let repo = subject.pullRequest?.repo ?? ""
            return """
                Deploy this PR's changes, then check that the deployment worked. This overrides the commit-only rules \
                above for the deploy step itself.

                1. Find out how this repo ships a change: its CLAUDE.md and README, `.github/workflows`, Terraform \
                directories, deploy scripts. It may be a `terraform apply` of this branch, a merge into \
                `\(subject.base)` that triggers a deploy workflow, or something else. If you can't tell, stop and ask \
                instead of guessing.
                2. Check it is ready: required checks green and the PR approved where the repo requires it \
                (`gh pr view \(subject.pullRequest?.number ?? 0) -R \(repo) --json reviewDecision,mergeStateStatus,statusCheckRollup`). \
                If not, stop and say what is missing.
                3. Apply it. For Terraform, run `plan` first and read it: if it destroys or replaces anything the PR \
                doesn't mean to, stop and show the plan instead of applying. For a merge, merge the way the repo \
                usually does (`gh pr merge`), never with admin override.
                4. Follow the deployment to the end: the workflow runs it triggers (`gh run list`, `gh run watch`), the \
                apply output, and the deployed service's logs and health where you can reach them. Look for errors, \
                failed rollouts, crash loops and error-rate jumps right after the deploy.

                End with what was deployed, where, and any error you found with its evidence. Don't roll back on your \
                own: if something is broken, say so and propose the fix or rollback.
                """
        case .continueProject:
            return "Continue this project's work, starting from its notes. The user's instructions:\n\n\(instructions)"
        case .custom, .smartPublish, .smartDeploy, .newThread:
            return instructions
        }
    }

    private var detailSection: String? {
        switch details {
        case .none:
            return nil
        case .failingChecks(let checks):
            guard !checks.isEmpty else { return "## Failing checks\n\nNo failing check was found; look at `gh pr checks`." }
            return "## Failing checks\n\n" + checks.map(Self.format).joined(separator: "\n\n")
        case .feedback(let feedback):
            guard !feedback.isEmpty else { return "## Review feedback\n\nNo unresolved feedback was found." }
            var parts: [String] = []
            if !feedback.threads.isEmpty {
                parts.append("## Unresolved review threads\n\n" + feedback.threads.map(Self.format).joined(separator: "\n\n"))
            }
            if !feedback.reviews.isEmpty {
                let reviews = feedback.reviews.map { "- \(Self.format($0.comment, note: $0.state))" }
                parts.append("## Reviews\n\n" + reviews.joined(separator: "\n"))
            }
            if !feedback.comments.isEmpty {
                let comments = feedback.comments.map { "- \(Self.format($0, note: nil))" }
                parts.append("## Conversation comments\n\n" + comments.joined(separator: "\n"))
            }
            return parts.joined(separator: "\n\n")
        }
    }

    private static func format(_ check: FailingCheck) -> String {
        var lines = ["### \(check.workflow.isEmpty ? check.name : "\(check.workflow) / \(check.name)") — \(check.state)"]
        if let link = check.link { lines.append(check.jobId.map { "\(link) (job \($0))" } ?? link) }
        if let log = check.log { lines.append("```text\n\(log)\n```") }
        return lines.joined(separator: "\n")
    }

    private static func format(_ thread: ReviewThread) -> String {
        let location = thread.line.map { "\(thread.path):\($0)" } ?? thread.path
        let heading = "### \(location)\(thread.isOutdated ? " (outdated)" : "")"
            + (thread.isBotThread ? " — bot thread `\(thread.id)`" : "")
        return ([heading] + thread.comments.map { "- \(format($0, note: nil))" }).joined(separator: "\n")
    }

    /// "@login (bot, COMMENTED) <url>" then the body as a quote.
    private static func format(_ comment: FeedbackComment, note: String?) -> String {
        let tags = [comment.isBot ? "bot" : "human", note].compactMap { $0 }.joined(separator: ", ")
        var body = comment.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.count > maxBodyLength { body = String(body.prefix(maxBodyLength)) + "…" }
        let quoted = body.split(separator: "\n", omittingEmptySubsequences: false).map { "  > \($0)" }.joined(separator: "\n")
        return "@\(comment.author) (\(tags))\(comment.url.map { " \($0)" } ?? "")\n\(quoted)"
    }
}
