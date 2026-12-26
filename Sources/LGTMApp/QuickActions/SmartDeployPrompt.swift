import Foundation

/// The first message of a Smart Deploy session: ship several ready PRs in the order they need.
struct SmartDeployPrompt: Hashable, Sendable {
    var pullRequests: [RemotePR]
    /// Each repo's local clone.
    var clones: [String: String]
    /// The rest of the group, which isn't ready.
    var leftOut: [ProjectItem] = []
    /// The name of the group they ship as.
    var goal: String?
    /// The project they are all in.
    var project: ProjectBrief?

    func text(instructions: String = "") -> String {
        var sections = [header, "## Task\n\n\(task)"]
        let instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instructions.isEmpty {
            sections.append("## The user's instructions\n\nThey win over the task above where the two disagree.\n\n\(instructions)")
        }
        if let project { sections.append(project.section) }
        return sections.joined(separator: "\n\n")
    }

    private var header: String {
        let what = goal.map { "deploy these \(pullRequests.count) PRs, which ship together as “\($0)”." }
            ?? "deploy these \(pullRequests.count) PRs together."
        var lines = ["Smart Deploy from LGTM: \(what)", ""]
        for pr in pullRequests {
            let head = pr.headOid.map { ", at `\($0)`" } ?? ""
            lines.append("- \(pr.repo)#\(pr.number) \(pr.url.absoluteString) “\(pr.title)”: `\(pr.headRef)` into `\(pr.baseRef ?? "main")`\(head)")
        }
        for repo in clones.keys.sorted() { lines.append("- Clone of \(repo): \(clones[repo] ?? "")") }
        if let project { lines.append(project.headerLine) }
        if !leftOut.isEmpty {
            lines += ["", "In the same group but not ready, so don't deploy them:", ""]
            lines += leftOut.map { item in
                switch item {
                case .pullRequest(let pr): "- \(pr.repo)#\(pr.number) “\(pr.title)”: \(pr.deployBlocker ?? "another session is working on it")"
                case .trial(let trial): "- Trial `\(trial.id)` “\(trial.title)”: not published"
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private var task: String {
        """
        Deploy these PRs in the order they need, together where that is safe, and check that each deployment worked.

        1. Find out how each repo ships a change: its CLAUDE.md and README, `.github/workflows`, Terraform directories, \
        deploy scripts. It may be a `terraform apply` of the branch, a merge into the base that triggers a deploy \
        workflow, or something else. If you can't tell, stop and ask instead of guessing.
        2. Read every PR (`gh pr view <number> -R <owner/repo>` and `gh pr diff <number> -R <owner/repo>`) and plan the \
        order. A PR stacked on another's branch goes after it. What others rely on goes first: a migration before the \
        code that reads it, an API before its clients. Follow any order the descriptions give. Independent PRs can go at \
        the same time, and ones that ship through the same workflow can share one rollout if the repo allows it.
        3. Before deploying anything, check that every PR is ready: still at the commit above, required checks green and \
        approved where the repo requires it (`gh pr view <number> -R <owner/repo> --json \
        headRefOid,reviewDecision,mergeStateStatus,statusCheckRollup`). Leave out one that isn't, one that needs a PR \
        that isn't deployed or in this list, and whatever depends on them. If what remains doesn't work on its own, stop \
        and say what is missing.
        4. Apply the plan. For a merge, merge the way the repo usually does \
        (`gh pr merge --match-head-commit <commit>`), never with admin override. For Terraform, run `plan` first and read \
        it: if it destroys or replaces anything the PRs don't mean to, stop and show the plan. Never apply one branch \
        after another on the same state, since the second undoes what the first added: merge the first one before, or \
        plan from a base that has both.
        5. Follow each deployment to the end before starting one that depends on it: the workflow runs it triggers \
        (`gh run list`, `gh run watch`), the apply output, and the service's logs and health where you can reach them. \
        If something is broken, start nothing more and don't roll back on your own: say so and propose the fix or rollback.

        Leave the clones above on the branch they are on, with their changes: when you need a PR's files, use \
        `git worktree add --detach` and remove that worktree when done. Never commit to these branches, rebase or \
        force-push them; if one needs it, stop and say so.

        End with one line per PR: what was deployed and where, or why it wasn't, and any error you found with its evidence.
        """
    }
}

extension RemotePR {
    /// What keeps it out of a Smart Deploy, or nil when it is ready.
    var deployBlocker: String? {
        if isReadyToDeploy { return nil }
        return hasConflicts ? "Conflicts" : section.title
    }
}
