import Foundation

/// The first message of a Smart Publish session: link PRs the user just published together.
struct SmartPublishPrompt: Hashable, Sendable {
    var pullRequests: [RemotePR]
    /// The name of the group they ship as; some of its PRs may have been open already.
    var goal: String?

    func text(instructions: String = "") -> String {
        var sections = [header, "## Task\n\n\(task)"]
        let instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instructions.isEmpty {
            sections.append("## The user's instructions\n\nThey win over the task above where the two disagree.\n\n\(instructions)")
        }
        return sections.joined(separator: "\n\n")
    }

    private var header: String {
        let what = goal.map { "these \(pullRequests.count) PRs ship together as “\($0)”." }
            ?? "the user just published these \(pullRequests.count) PRs together."
        var lines = ["Smart Publish from LGTM: \(what)", ""]
        for pr in pullRequests {
            lines.append("- \(pr.repo)#\(pr.number) \(pr.url.absoluteString) “\(pr.title)”: `\(pr.headRef)` into `\(pr.baseRef ?? "main")`")
        }
        return lines.joined(separator: "\n")
    }

    private var task: String {
        """
        Edit each PR's description so a reviewer who opens any one of them finds the others and knows how they relate.

        1. Read each PR: `gh pr view <number> -R <owner/repo> --json title,body,baseRefName,headRefName` and \
        `gh pr diff <number> -R <owner/repo>`.
        2. Work out how they relate. A PR whose base is another's branch is stacked on it and merges after it; \
        otherwise say whether one needs another merged first or they are independent parts of one change.
        3. Rewrite each body with `gh pr edit <number> -R <owner/repo> --body-file <file>`: keep what it says and add a \
        short section linking every other PR as `owner/repo#n`, one line each on how it relates, with the merge order \
        when there is one. If the body already has such a section, replace it instead of adding a second.

        Reviewers see only GitHub: don't mention LGTM, trials, this session, unpublished branches or a private project, \
        \(goal == nil ? "" : "don't quote the group's name, ")and don't link anything that isn't on GitHub.

        Change only the descriptions: not titles, code, branches, reviewers or labels, and post no comments, unless the \
        user's instructions ask for it. Leave this checkout as it is. End with one line per PR saying what you added.
        """
    }
}
